import Foundation
import Networking
import Testing

@testable import Web

@Suite struct TreeTraversalTests {
    private func check(_ markup: String, _ script: String) async throws {
        let page = Page(
            html: """
                <section>\(markup)</section><script>
                  const root = document.querySelector('section');
                  function check(ok, message) { if (!ok) throw new Error(message); }
                  function rejects(name, action) {
                    try { action(); } catch (error) { return error.name === name; }
                    return false;
                  }
                  try {
                    \(script)
                    document.title = "passed";
                  } catch (error) { document.title = String(error); }
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "passed")
    }

    @Test func containmentFollowsOrdinaryParentsAcrossTreeBoundaries() async throws {
        try await check(
            "<template><b id=item>text</b></template>",
            """
            const template = root.firstChild, fragment = template.content;
            const item = fragment.firstChild, text = item.firstChild;
            const fake = Object.create(Node.prototype);
            for (const name of ["contains", "isEqualNode", "isSameNode"]) {
              const method = Node.prototype[name];
              check(method.length === 1 && method === root[name] && method.call(text, text) &&
                !root[name](null) && !root[name](undefined), name + " identity and nullable argument");
              check(rejects("TypeError", () => method.call(fake, null)) &&
                rejects("TypeError", () => root[name]()) &&
                rejects("TypeError", () => root[name](fake)), name + " conversion");
            }
            const attr = item.getAttributeNode("id");
            check(attr.contains(attr) && !item.contains(attr) && !attr.contains(item) &&
              rejects("TypeError", () => attr.contains(1)), "attribute ownership");
            check(fragment.contains(text) && !template.contains(text) && !document.contains(text),
              "template content");
            root.append(fragment);
            check(document.contains(text) && root.contains(item) && !fragment.contains(item), "insertion");
            item.remove();
            check(!document.contains(item) && item.contains(text) && !text.contains(item), "detached");
            const shadow = root.attachShadow({mode: "closed"});
            shadow.append(item);
            check(shadow.contains(text) && !root.contains(shadow) && !document.contains(text), "shadow tree");
            """
        )
    }

    @Test func nodeEqualityComparesLiveStructureAcrossDocuments() async throws {
        try await check(
            "<div a=1 b=2><i>one</i><!--two--></div>",
            """
            const parser = new DOMParser(), left = root.firstChild;
            const other = parser.parseFromString("<div b=2 a=1><i>one</i><!--two--></div>", "text/html");
            const right = other.body.firstChild;
            right.remove();
            Object.defineProperty(right, "attributes", { get() { throw Error(); } });
            check(left.isEqualNode(right) && !left.isSameNode(right), "detached node and attribute order");
            const shadow = left.attachShadow({mode: "closed"});
            check(!shadow.isEqualNode(document.createDocumentFragment()), "distinct fragment interfaces");
            shadow.append("hidden");
            check(left.isEqualNode(right), "ordinary children only");
            right.firstChild.firstChild.data = "two";
            check(!left.isEqualNode(right), "descendant data");
            right.firstChild.firstChild.data = "one";
            right.appendChild(right.firstChild);
            check(!right.isEqualNode(left), "sibling order");
            right.appendChild(right.firstChild);
            right.setAttribute("b", "3");
            check(!left.isEqualNode(right), "attribute value");
            const doc = markup => parser.parseFromString(markup, "text/html");
            const a = doc("<!DOCTYPE html>");
            check(a.isEqualNode(document.implementation.createHTMLDocument()) &&
              !a.isEqualNode(doc("<!DOCTYPE html SYSTEM 'alternate'>")), "document and doctype");
            """
        )
    }

    @Test func characterDataEditsUseUTF16AfterArgumentConversion() async throws {
        try await check(
            "",
            #"""
            const high = "\uD800", low = "\uDC07";
            const text = new Text(high);
            text.appendData({toString() { text.data = "x" + high; return low; }});
            check(text.length === 3 && text.substringData(2, -1) === low, "append after conversion");
            text.insertData(2, "!");
            check(text.data === "x" + high + "!" + low, "insert between surrogates");
            text.deleteData(2, 1);
            check(text.data === "x" + high + low, "rejoin");
            check(rejects("IndexSizeError", () => text.replaceData(1, 0,
              {toString() { text.data = ""; return low; }})) && text.length === 0, "live bounds");
            const attr = document.createAttribute("a");
            const content = Object.getOwnPropertyDescriptor(Node.prototype, "textContent");
            content.set.call(attr, high);
            check(attr.value === high && content.get.call(attr) === high, "attribute");
            """#
        )
    }

    @Test func textNodeBoundariesPreserveUTF16ThroughCloningAndNormalization() async throws {
        try await check(
            "<i></i>",
            #"""
            const high = "\uD83D", low = "\uDE00", pair = high + low;
            const parent = root.firstChild;
            parent.textContent = {toString() { return pair; }};
            const first = parent.firstChild, last = first.splitText(1);
            check(first.data === high && last.nodeValue === low && first.wholeText === pair &&
              root.textContent === pair, "split");
            const comment = document.createComment(high);
            parent.append(comment, low);
            const copy = root.cloneNode(true);
            check(copy.isEqualNode(root) && copy.firstChild.firstChild.data === high &&
              copy.textContent === pair + low && !comment.isEqualNode(new Comment("\uFFFD")), "clone");
            const observer = new MutationObserver(() => {});
            observer.observe(parent, {subtree:true, childList:true, characterDataOldValue:true});
            root.normalize();
            const records = observer.takeRecords();
            check(first.data === pair && first.nextSibling === comment && last.parentNode === null &&
              records[0].oldValue === high && records[1].removedNodes[0] === last, "normalize");
            comment.data = undefined;
            check(comment.data === "undefined", "non-nullable data");
            comment.nodeValue = undefined;
            check(comment.data === "", "nullable nodeValue");
            check(rejects("TypeError", () => Text.prototype.splitText.call(comment, 0)) &&
              rejects("TypeError", () => CharacterData.prototype.appendData.call(parent, "")), "receiver");
            """#
        )
    }

    @Test func nodeEqualityDistinguishesNamesAndCharacterData() async throws {
        try await check(
            "<i title=é></i>",
            """
            const item = root.firstChild, attr = item.getAttributeNode("title");
            const copy = document.createAttribute("title");
            copy.value = "é";
            check(copy.isEqualNode(attr) && !copy.isSameNode(attr) &&
              attr.isSameNode(item.attributes[0]), "attribute ownership and identity");
            item.removeAttributeNode(attr);
            attr.value = "e\\u0301";
            check(!attr.isEqualNode(copy) && !attr.isEqualNode(item), "detached attribute");
            const text = document.createTextNode("é");
            check(!text.isEqualNode(document.createComment("é")) &&
              !text.isEqualNode(document.createTextNode("e\\u0301")), "type and exact character data");
            const create = (ns, name) => document.createElementNS(ns, name);
            const element = create("urn:a", "p:x");
            check(element.isEqualNode(create("urn:a", "p:x")) && !element.isEqualNode(create("urn:b", "p:x")) &&
              !element.isEqualNode(create("urn:a", "q:x")) && !element.isEqualNode(create("urn:a", "p:X")),
              "namespace, prefix, local name");
            """
        )
    }

    @Test func clonedNodesHaveIndependentDataAndNoListenersOrExpandos() async throws {
        try await check(
            "<x-item title=a id=b>one<!--two--></x-item>",
            """
            class Item extends HTMLElement {}
            customElements.define("x-item", Item);
            const item = root.firstChild, clone = Node.prototype.cloneNode;
            check(clone.length === 0 && rejects("TypeError", () => clone.call(Object.create(Node.prototype))),
              "receiver");
            const shallow = item.cloneNode();
            check(shallow instanceof Item && !shallow.firstChild && !shallow.parentNode &&
              shallow.ownerDocument === document &&
              shallow.getAttributeNames().join() === "title,id", "shallow copy");
            let calls = 0;
            item.note = 1;
            item.addEventListener("ping", () => calls++);
            const deep = clone.call(item, {});
            check(deep.isEqualNode(item) && deep.firstChild !== item.firstChild &&
              deep.firstChild.parentNode === deep && !deep.isConnected, "independent subtree");
            const attr = deep.attributes[0].cloneNode();
            deep.attributes[0].value = "new";
            deep.firstChild.data = "changed";
            deep.dispatchEvent(new Event("ping"));
            item.dispatchEvent(new Event("ping"));
            check(!attr.ownerElement && attr.ownerDocument === document && attr.value === "a" &&
              item.getAttribute("title") === "a" && item.textContent === "one" &&
              calls === 1 && deep.note === undefined, "isolation");
            """
        )
    }

    @Test func cloningUsesTheDestinationDocumentForHostedTrees() async throws {
        try await check(
            "<template><i>text</i></template>",
            """
            const template = root.firstChild;
            const shadow = root.attachShadow({mode: "open", clonable: true});
            shadow.append(template.content.cloneNode(true));
            const shallow = root.cloneNode();
            check(!shallow.firstChild && shallow.shadowRoot.host === shallow &&
              shallow.shadowRoot.firstChild.textContent === "text", "clonable shadow tree");
            check(rejects("NotSupportedError", () => shadow.cloneNode(true)), "shadow root");
            check(!template.cloneNode().content.firstChild, "shallow template");
            history.pushState(null, "", "/new");
            const doc = document.cloneNode(true), host = doc.querySelector("section");
            const content = host.firstChild.content;
            check(doc.URL === document.URL && doc.defaultView === null && host.ownerDocument === doc &&
              host.shadowRoot.firstChild.ownerDocument === doc, "cloned document");
            check(content.ownerDocument !== doc && content.ownerDocument !== template.content.ownerDocument &&
              content.firstChild.ownerDocument === content.ownerDocument &&
              content.firstChild.textContent === "text", "inert owner");
            const imported = doc.importNode(root, true);
            check(imported.ownerDocument === doc && imported.shadowRoot.firstChild.ownerDocument === doc &&
              imported.firstChild.content.ownerDocument === content.ownerDocument, "imported hosted trees");
            """
        )
    }

    @Test func importingTemplateContentsCreatesIndependentNodesInTheReceivingDocument() async throws {
        try await check(
            "<template><x-item>one</x-item></template>",
            """
            const source = root.firstChild.content, item = source.firstChild;
            class Item extends HTMLElement {}
            customElements.define("x-item", Item);
            item.setAttributeNS("urn:a", "p:key", "a");
            const attr = item.attributes[0];
            let calls = 0;
            item.addEventListener("ping", () => calls++);
            const copy = document.importNode(source, true), imported = copy.firstChild;
            check(copy.ownerDocument === document && imported instanceof Item &&
              imported.firstChild.ownerDocument === document && !copy.parentNode, "destination");
            imported.dispatchEvent(new Event("ping"));
            imported.firstChild.data = "two";
            root.append(copy);
            check(!calls && source.firstChild === item && item.textContent === "one" &&
              root.lastChild === imported && imported.attributes[0].isEqualNode(attr), "independence");
            const detached = document.importNode(attr);
            check(detached.ownerDocument === document && !detached.ownerElement &&
              detached.isEqualNode(attr) && attr.ownerElement === item, "attribute");
            """
        )
    }

    @Test func importOptionsAndSourceRestrictions() async throws {
        try await check(
            "<i>text</i>",
            """
            const method = Document.prototype.importNode, other = document.implementation.createHTMLDocument();
            check(method.length === 1 && rejects("TypeError", () => method.call(root, root)) &&
              rejects("TypeError", () => document.importNode()) &&
              rejects("TypeError", () => document.importNode(Object.create(Node.prototype))), "arguments");
            check(!other.importNode(root).firstChild && !other.importNode(root, {selfOnly:true}).firstChild &&
              other.importNode(root, {}).firstChild.ownerDocument === other, "depth");
            const shadow = root.attachShadow({mode:"closed"});
            check(rejects("NotSupportedError", () => document.importNode(shadow)) &&
              rejects("NotSupportedError", () => document.importNode(other)) &&
              rejects("TypeError", () => document.importNode(root, {customElementRegistry:{}})) &&
              rejects("NotSupportedError", () => other.importNode(root, {customElementRegistry:customElements})),
              "unsupported sources and registry");
            """
        )
    }

    @Test func deepCloningPreservesAllTemplateDescendants() async throws {
        try await check(
            "<template><i></i></template>",
            """
            const template = root.firstChild;
            for (let i = 0; i < 15; ++i) template.content.append(template.cloneNode(true).content);
            check(template.content.childNodes.length === 32768, "all descendants copied");
            check(template.content.firstChild.localName === "i", "source remains intact");
            """
        )
    }

    @Test func traversalGettersValidateTheirReceiversAndReadTheCurrentTree() async throws {
        try await check(
            "a<i id=item></i>",
            """
            function getter(type, key, node, invalid) {
              const d = Object.getOwnPropertyDescriptor(type.prototype, key);
              check(d && d.enumerable && d.configurable && d.set === undefined &&
                !Object.getOwnPropertyDescriptor(node, key), key + " descriptor");
              check(d.get.call(node) === node[key] &&
                rejects("TypeError", () => d.get.call(invalid)), key + " receiver");
              return d.get;
            }
            const text = root.firstChild, item = root.lastChild, attr = item.getAttributeNode("id");
            const fake = Object.create(Node.prototype);
            const first = getter(Node, "firstChild", root, fake);
            const next = getter(Node, "nextSibling", text, null);
            check(first.call(document) === document.documentElement && first.call(text) === null &&
              first.call(root) === text && next.call(text) === item && next.call(item) === null, "links");
            for (const key of ["parentNode", "parentElement", "lastChild", "previousSibling", "childNodes", "ownerDocument"])
              getter(Node, key, root, fake);
            const has = Node.prototype.hasChildNodes;
            check(root.hasChildNodes === has && has.call(root) && !has.call(text) && !has.call(attr) &&
              rejects("TypeError", () => has.call(fake)), "hasChildNodes");
            check(attr.childNodes.length === 0 && attr.parentNode === null && attr.ownerDocument === document, "attribute");
            const fragment = document.createDocumentFragment();
            for (const key of ["children", "childElementCount", "firstElementChild", "lastElementChild"]) {
              getter(Document, key, document, fragment);
              getter(DocumentFragment, key, fragment, root);
              getter(Element, key, root, document);
            }
            for (const key of ["previousElementSibling", "nextElementSibling"]) {
              getter(Element, key, item, text);
              getter(CharacterData, key, text, item);
            }
            fragment.append(text);
            check(first.call(fragment) === text && first.call(root) === item && next.call(text) === null, "move");
            """
        )
    }

    @Test func elementNavigationTracksDirectChildrenAcrossMovesAndRemovals() async throws {
        try await check(
            "start<i id=one><b></b></i>text<!--note--><svg></svg>end",
            """
            const html = document.documentElement, elements = root.children;
            const first = root.querySelector('i'), last = root.querySelector('svg');
            const text = first.nextSibling, note = last.previousSibling;
            const descriptor = Object.getOwnPropertyDescriptor(Node.prototype, "parentElement");
            check(descriptor && descriptor.set === undefined && descriptor.get.call(text) === root, "parent getter");
            check(rejects("TypeError", () => descriptor.get.call(Object.create(Node.prototype))) &&
              rejects("TypeError", () => descriptor.get.call(null)), "invalid parent receiver");
            check(document.parentElement === null && html.parentElement === null &&
              html.parentNode === document, "document parent");
            const attr = first.getAttributeNode("id");
            check(attr.ownerElement === first && attr.parentElement === null &&
              descriptor.get.call(attr) === null, "attribute parent");
            check(first.parentElement === root && last.parentElement === root &&
              text.parentElement === root && note.parentElement === root, "element parent");
            check(document.firstElementChild === html && document.lastElementChild === html &&
              document.childElementCount === 1 && document.children[0] === html, "document");
            check(document.nextElementSibling === undefined && document.previousElementSibling === undefined &&
              text.children === undefined && text.firstElementChild === undefined &&
              note.lastElementChild === undefined && note.childElementCount === undefined, "receivers");
            check(root.firstElementChild === first && root.lastElementChild === last && root.childElementCount === 2 &&
              elements === root.children && elements.namedItem('one') === first && elements.item(1) === last, "children");
            check(first.previousElementSibling === null && first.nextElementSibling === last &&
              last.previousElementSibling === first && last.nextElementSibling === null, "siblings");
            check(text.nextElementSibling === last && note.previousElementSibling === first, "character data");
            first.append(last);
            check(last.parentElement === first && last.parentNode === first, "new parent");
            check(elements.length === 1 && root.lastElementChild === first && first.lastElementChild === last &&
              first.nextElementSibling === null && last.previousElementSibling === first.firstChild, "move");
            first.remove();
            check(first.parentElement === null && last.parentElement === first, "detached subtree");
            check(elements.length === 0 && root.childElementCount === 0 && root.firstElementChild === null &&
              root.lastElementChild === null && note.previousElementSibling === null, "removal");
            """
        )
    }

    @Test func elementIDsUseExactCodeUnitsAndFollowSubtreesInTreeOrder() async throws {
        try await check(
            "<div><b></b></div><i></i>",
            #"""
            const group = root.firstChild, a = group.firstChild, b = root.lastChild;
            const find = id => document.getElementById(id);
            for (const [first, second] of [["\u00e9", "e\u0301"], ["\ud800", "\ud801"]]) {
              a.id = first;
              b.id = second;
              check(find(first) === a && find(second) === b, "distinct ID strings");
              b.setAttribute("id", first);
              check(find(first) === a && !find(second), "duplicate");
              root.append(group);
              check(find(first) === b, "subtree moved");
              b.removeAttribute("id");
              check(find(first) === a, "first entry removed");
              group.remove();
              check(!find(first), "subtree detached");
              root.prepend(group);
              check(find(first) === a, "subtree restored");
            }
            """#
        )
    }

    @Test func insertBeforeMovesNodesAndRepairsTraversal() async throws {
        try await check(
            "<i></i>text<b></b>",
            """
            const a = root.firstChild, text = a.nextSibling, b = root.lastChild;
            const insert = Node.prototype.insertBefore;
            check(insert.length === 2 && root.insertBefore === insert, "prototype");
            const it = document.createNodeIterator(root);
            it.nextNode();
            check(it.nextNode() === a && insert.call(root, a, b) === a, "return node");
            check(it.referenceNode === root && it.nextNode() === text && it.nextNode() === a, "iterator");
            const observer = new MutationObserver(() => {});
            observer.observe(root, { childList: true });
            root.insertBefore(a, a);
            const records = observer.takeRecords();
            check(records.length === 2 && records[0].removedNodes[0] === a && records[1].addedNodes[0] === a &&
              records[1].previousSibling === text && records[1].nextSibling === b, "self reference");
            check(root.insertBefore(b, text) === b && root.firstChild === b, "move to front");
            check(root.insertBefore(b, undefined) === b && root.lastChild === b &&
              root.insertBefore(text, null) === text && root.lastChild === text, "append");
            """
        )
    }

    @Test func replaceChildGroupsFragmentInsertionAndReportsSiblingAdoptionFirst() async throws {
        try await check(
            "<i></i>old<b></b>",
            """
            const left = root.firstChild, old = left.nextSibling, right = root.lastChild;
            const fragment = document.implementation.createHTMLDocument().createDocumentFragment();
            fragment.append("one", "two");
            const a = fragment.firstChild, b = fragment.lastChild;
            const observer = new MutationObserver(() => {});
            for (const target of [root, fragment]) observer.observe(target, {childList:true});
            const replace = Node.prototype.replaceChild;
            check(root.replaceChild === replace && replace.length === 2 &&
              replace.call(root, fragment, old) === old && !old.parentNode &&
              a.ownerDocument === document && b.ownerDocument === document, "adoption");
            let records = observer.takeRecords(), change = records[1];
            check(records.length === 2 && records[0].target === fragment &&
              records[0].removedNodes.length === 2 && change.target === root &&
              change.previousSibling === left && change.nextSibling === right &&
              change.removedNodes[0] === old && change.addedNodes.length === 2 &&
              change.addedNodes[0] === a && change.addedNodes[1] === b, "combined record");
            check(root.replaceChild(b, a) === a && left.nextSibling === b, "next sibling");
            records = observer.takeRecords();
            check(records.length === 2 && records[0].removedNodes[0] === b &&
              records[1].removedNodes[0] === a && records[1].addedNodes[0] === b &&
              records[1].nextSibling === right, "adopt before replacing");
            check(root.replaceChild(b, b) === b && b.nextSibling === right, "same node");
            records = observer.takeRecords();
            check(records.length === 2 && records[0].removedNodes[0] === b &&
              !records[1].removedNodes.length && records[1].addedNodes[0] === b, "reinsert");
            check(root.replaceChild(fragment, b) === b && left.nextSibling === right &&
              observer.takeRecords().length === 1, "empty fragment");
            """
        )
    }

    @Test func insertBeforeRejectsInvalidArgumentsWithoutMovingNodes() async throws {
        try await check(
            "<i>old</i>",
            """
            const item = root.firstChild, text = item.firstChild, outside = document.createElement("aside");
            const observer = new MutationObserver(() => {});
            observer.observe(root, { childList: true, subtree: true });
            check(rejects("TypeError", () => root.insertBefore(item)) &&
              rejects("TypeError", () => root.insertBefore({}, null)) &&
              rejects("TypeError", () => root.insertBefore(item, {})) &&
              rejects("TypeError", () => root.insertBefore.call({}, item, null)), "arguments");
            check(rejects("HierarchyRequestError", () => text.insertBefore(item, outside)) &&
              rejects("HierarchyRequestError", () => item.insertBefore(root, outside)) &&
              rejects("NotFoundError", () => document.insertBefore(text, outside)) &&
              rejects("HierarchyRequestError", () => document.insertBefore(text, null)), "precedence");
            check(rejects("NotFoundError", () => root.insertBefore(item, text)) &&
              rejects("NotFoundError", () => root.insertBefore(item, outside)), "wrong parent");
            const attr = document.createAttribute("key");
            check(rejects("TypeError", () => root.replaceChild(item, null)) &&
              rejects("TypeError", () => root.replaceChild.call({}, item, text)) &&
              rejects("HierarchyRequestError", () => text.replaceChild(item, outside)) &&
              rejects("HierarchyRequestError", () => item.replaceChild(root, attr)) &&
              rejects("NotFoundError", () => root.replaceChild(item, attr)) &&
              rejects("NotFoundError", () => root.replaceChild(attr, outside)) &&
              rejects("HierarchyRequestError", () => root.replaceChild(attr, item)), "replacement");
            check(root.firstChild === item && item.firstChild === text && !observer.takeRecords().length, "unchanged");
            """
        )
    }

    @Test func xmlDocumentsAdoptDoctypesAfterValidatingTheRoot() async throws {
        try await check(
            "",
            """
            const empty = new Document();
            check(empty.documentElement === null && empty.defaultView === null && empty.domain === document.domain &&
              empty.URL === "about:blank" && empty.contentType === "application/xml", "detached XML document");
            check(empty.createElement("Box").localName === "Box" && empty.createCDATASection("a").data === "a" &&
              Object.getPrototypeOf(empty.cloneNode()) === Document.prototype, "XML behavior and interface");
            const impl = document.implementation, type = impl.createDocumentType("p:Box", "id", "/path");
            check(type instanceof DocumentType && type.ownerDocument === document &&
              type.name === "p:Box" && type.publicId === "id" && type.systemId === "/path", "doctype");
            const xml = impl.createDocument("urn:shapes", type.name, type), box = xml.documentElement;
            check(xml instanceof XMLDocument && xml instanceof Document && xml.defaultView === null &&
              xml.domain === document.domain && xml.contentType === "application/xml", "document");
            check(xml.firstChild === type && type.nextSibling === box && type.ownerDocument === xml &&
              box.nodeName === "p:Box" && box.prefix === "p" && box.namespaceURI === "urn:shapes" &&
              box.localName === "Box" && box.ownerDocument === xml, "root and type");
            check(rejects("NamespaceError", () => impl.createDocument(null, "p:Box", type)) &&
              rejects("InvalidCharacterError", () => impl.createDocument("urn:x", "bad name", type)) &&
              rejects("TypeError", () => impl.createDocument(null, "", box)) &&
              rejects("InvalidCharacterError", () => impl.createDocumentType("x>", "", "")) &&
              xml.doctype === type, "failure is atomic");
            const next = xml.implementation.createDocument(null, null, type);
            check(next.documentElement === null && xml.doctype === null && next.doctype === type &&
              type.ownerDocument === next && xml.implementation.createDocumentType("", "", "").ownerDocument === xml,
              "adoption");
            const item = xml.createElement("More:Data");
            check(item.localName === "More:Data" && item.prefix === null && item.namespaceURI === null &&
              xml.createAttribute("Name").name === "Name", "case-sensitive names");
            const xhtml = impl.createDocument("http://www.w3.org/1999/xhtml", "html");
            const elem = xhtml.createElement("div");
            elem.setAttribute("Key", "X");
            check(xhtml.contentType === "application/xhtml+xml" && elem instanceof HTMLElement &&
              elem.tagName === "div" && elem.getAttribute("key") === null && elem.getAttribute("Key") === "X",
              "XHTML");
            """
        )
    }

    @Test func cdataParticipatesInWholeTextButStaysSeparateWhenNormalized() async throws {
        try await check(
            "",
            """
            check(rejects("NotSupportedError", () => document.createCDATASection("]]>")), "HTML");
            const xml = document.implementation.createDocument("http://www.w3.org/2000/svg", "svg");
            check(rejects("InvalidCharacterError", () => xml.createCDATASection("a]]>b")), "terminator");
            const text = xml.createCDATASection("bc"), element = xml.documentElement;
            check(text instanceof CDATASection && text instanceof Text && text.nodeName === "#cdata-section" &&
              text.nodeType === Node.CDATA_SECTION_NODE && text.ownerDocument === xml &&
              rejects("HierarchyRequestError", () => xml.appendChild(text)), "type");
            element.append("a", text, "d");
            element.normalize();
            check(text.wholeText === "abcd" && text.splitText(1).constructor === Text &&
              element.textContent === "abcd" && text.nodeValue === "b", "text");
            const copy = xml.cloneNode(true);
            check(copy instanceof XMLDocument && copy.contentType === "image/svg+xml" &&
              copy.documentElement.childNodes[1] instanceof CDATASection && copy.isEqualNode(xml), "copy");
            """
        )
    }

    @Test func processingInstructionsHaveAnImmutableXmlNameAndMutableData() async throws {
        try await check(
            "",
            #"""
            for (const name of ["1a", "a b", "a\uD800", "\u{F0000}"]) {
              check(rejects("InvalidCharacterError", () => document.createProcessingInstruction(name, "")), name);
            }
            check(rejects("InvalidCharacterError", () => document.createProcessingInstruction("a", "x?>y")),
              "terminator");
            const pi = document.createProcessingInstruction("a:\u{10000}", "b");
            check(pi instanceof ProcessingInstruction && pi instanceof CharacterData && !(pi instanceof Text) &&
              pi.nodeType === Node.PROCESSING_INSTRUCTION_NODE && pi.target === "a:\u{10000}" &&
              pi.nodeName === pi.target && pi.ownerDocument === document, "instruction");
            const xml = document.implementation.createDocument(null, "root");
            xml.documentElement.append("a", pi, "b");
            pi.appendData("c");
            check(pi.ownerDocument === xml && pi.textContent === "bc" && xml.documentElement.textContent === "ab" &&
              pi.isEqualNode(pi.cloneNode()) && !pi.isEqualNode(xml.createProcessingInstruction("z", "bc")),
              "data and target");
            """#
        )
    }

    @Test func detachedHTMLDocumentsHaveTheirOwnTreeAndFactories() async throws {
        try await check(
            "<b id=one></b>",
            """
            const impl = document.implementation, create = DOMImplementation.prototype.createHTMLDocument;
            const get = Object.getOwnPropertyDescriptor(Document.prototype, "implementation").get;
            check(get.call(document) === impl && create === impl.createHTMLDocument &&
              create.length === 0 && rejects("TypeError", () => get.call(root)), "implementation");
            check(rejects("TypeError", () => create.call(Object.create(DOMImplementation.prototype))) &&
              rejects("TypeError", () => new DOMImplementation()), "receivers");
            const a = create.call(impl), b = a.implementation.createHTMLDocument("");
            check(a instanceof Document && a !== b && a.implementation !== impl &&
              a.implementation !== b.implementation && a.defaultView === null && a.location === null &&
              a.URL === "about:blank" && b.domain === "example.org" && b.contentType === "text/html", "metadata");
            const type = a.doctype;
            check(a.firstChild === type && type instanceof DocumentType && type.nodeName === "html" &&
              type.ownerDocument === a && type.nodeType === Node.DOCUMENT_TYPE_NODE && type.textContent === null &&
              type.nextSibling === a.documentElement && a.documentElement.firstChild === a.head &&
              a.documentElement.lastChild === a.body && a.body.ownerDocument === a, "tree");
            check(create.call(impl, {toString() {return " more  text ";}}).title === "more text", "title conversion");
            a.title = " one  two ";
            check(a.title === "one two" && b.title === "" && document.title === "", "independent title");
            const item = document.createElement.call(a, "DIV"), frag = a.createDocumentFragment();
            item.id = "one";
            const note = a.createComment("note"), text = a.createTextNode("data");
            check(item.ownerDocument === a && text.ownerDocument === a && note.ownerDocument === a &&
              a.createAttribute("key").ownerDocument === a, "factory ownership");
            item.append(text, note);
            frag.append(item);
            a.body.append(frag);
            const attr = item.getAttributeNode("id");
            check(attr.ownerDocument === a && frag.ownerDocument === a &&
              a.getElementById("one") === item && a.querySelector("body > div") === item &&
              item.getRootNode() === a && item.isConnected && document.getElementById("one") === root.firstChild,
              "scoped factories");
            const template = a.createElement("template"), shadow = item.attachShadow({mode:"open"});
            shadow.append(template);
            b.body.append(item);
            item.remove();
            check(item.ownerDocument === b && text.ownerDocument === b && attr.ownerDocument === b &&
              shadow.ownerDocument === b && template.ownerDocument === b &&
              template.content.ownerDocument === b.createElement("template").content.ownerDocument &&
              template.content.ownerDocument !== a.createElement("template").content.ownerDocument,
              "adopted subtree");
            const base = a.createElement("base"), link = a.createElement("a"), script = a.createElement("script");
            base.setAttribute("href", "https://other.test/folder/");
            a.head.append(base);
            link.href = script.src = "a b";
            check(link.href === "https://other.test/folder/a%20b" && script.src === link.href, "local base");
            b.body.append(script);
            check(script.src === "a b", "new base");
            check(rejects("HierarchyRequestError", () => b.body.append(type)) &&
              rejects("HierarchyRequestError", () => b.append(type)) && a.doctype === type, "doctype placement");
            """
        )
    }

    @Test func anchorComponentsResolveAgainstTheLiveBaseAndWriteBackToHref() async throws {
        try await check(
            "<a href='a b?q#first'></a>",
            """
            const link = root.firstChild;
            check(link.pathname === "/a%20b", "encoded path");
            history.replaceState(null, "", "/pages/start");
            check(link.pathname === "/pages/a%20b", "changed fallback");
            const alternate = document.createElement("base");
            alternate.href = "/alternate/";
            document.head.append(alternate);
            check(link.pathname === "/alternate/a%20b", "first base");
            alternate.setAttribute("href", "local/");
            check(link.pathname === "/pages/local/a%20b", "changed base");
            const earlier = document.createElement("base");
            earlier.href = "/moved/";
            document.head.prepend(earlier);
            check(link.pathname === "/moved/a%20b", "inserted first");
            document.head.append(earlier);
            check(link.pathname === "/pages/local/a%20b", "reordered");
            earlier.remove();
            alternate.remove();
            check(link.pathname === "/pages/a%20b", "removed bases");
            const base = document.createElement("base");
            base.setAttribute("href", "https://other.test:8080/folder/");
            document.head.append(base);
            check(link.origin === "https://other.test:8080" && link.pathname === "/folder/a%20b", "new base");
            link.pathname = "/next step";
            check(link.getAttribute("href") === "https://other.test:8080/next%20step?q#first", "write back");
            link.removeAttribute("href");
            link.hash = "#ignored";
            check(!link.hasAttribute("href") && link.protocol === ":" && link.pathname === "", "no address");
            link.href = "https://[";
            check(link.href === "https://[" && link.origin === "" && link.host === "", "invalid address");
            link.href = "mailto:a@example.org";
            link.pathname = "/ignored";
            check(link.pathname === "a@example.org" && link.origin === "null", "opaque path");
            """
        )
    }

    @Test func innerHTMLReplacesChildrenAfterConversionAndReportsOneMutation() async throws {
        try await check(
            "<i>old</i>",
            """
            const old = root.firstChild, live = root.children;
            const observer = new MutationObserver(() => {});
            observer.observe(root, {childList: true, subtree: true});
            function replace(value) { "use strict"; root.innerHTML = value; }
            replace({toString() { return "  &amp;<b>new</b>"; }});
            const records = observer.takeRecords();
            check(records.length === 1 && records[0].removedNodes[0] === old &&
              records[0].addedNodes[1] === live[0] && live[0].tagName === "B" &&
              root.firstChild.data === "  &" && old.parentNode === null, "replacement");
            const item = live[0];
            check(rejects("TypeError", () => replace(Symbol())) &&
              item === live[0] && !observer.takeRecords().length, "atomic failure");
            const text = "x".repeat(1048577);
            replace(text);
            check(root.innerHTML === text, "complete text round trip");
            replace(null);
            check(!root.firstChild && !live.length, "null clears the element");
            """
        )
    }

    @Test func outerHTMLReplacesOneChildAndPreservesItsSiblings() async throws {
        try await check(
            "before<i>old</i>after",
            """
            const left = root.firstChild, right = root.lastChild, old = root.firstElementChild;
            const observer = new MutationObserver(() => {});
            observer.observe(root, {childList: true});
            function replace(element, value) { "use strict"; element.outerHTML = value; }
            check(rejects("TypeError", () => replace(old, Symbol())) &&
              left.nextSibling === old && !observer.takeRecords().length, "atomic failure");
            replace(old, "a<b>b</b>");
            const records = observer.takeRecords(), record = records[0];
            check(records.length === 1 && record.previousSibling === left && record.nextSibling === right &&
              record.removedNodes.length === 1 && record.removedNodes[0] === old &&
              record.addedNodes.length === 2 && record.addedNodes[0] === left.nextSibling &&
              record.addedNodes[1] === right.previousSibling && root.innerHTML === "beforea<b>b</b>after",
              "grouped replacement");
            replace(old, "ignored");
            check(old.parentNode === null && old.outerHTML === "<i>old</i>" &&
              rejects("NoModificationAllowedError", () => replace(document.documentElement, "")), "parents");
            replace(root.firstElementChild, null);
            check(root.innerHTML === "beforeaafter", "null removes one child");
            """
        )
    }

    @Test func adjacentInsertionReportsTheFragmentAndSubsequentMoveInOrder() async throws {
        try await check(
            "<b></b><i></i>",
            #"""
            const [first, last] = root.children;
            const observer = new MutationObserver(() => {});
            observer.observe(root, {childList: true, subtree: true});
            first.insertAdjacentHTML("afterEND", "a<em>b</em>");
            const text = first.nextSibling, em = last.previousSibling;
            check(last.insertAdjacentElement("afterbegin", em) === em, "move");
            last.insertAdjacentText("beforeend", "<\uD800");
            const records = observer.takeRecords();
            check(records.length === 4 && records[0].previousSibling === first &&
              records[0].nextSibling === last && records[0].addedNodes.length === 2 &&
              records[0].addedNodes[0] === text && records[0].addedNodes[1] === em, "fragment");
            check(records[1].target === root && records[1].removedNodes[0] === em &&
              records[2].target === last && records[2].addedNodes[0] === em &&
              records[3].previousSibling === em && last.lastChild.data === "<\uD800", "order");
            check(rejects("TypeError", () => first.insertAdjacentElement("bad", text)) &&
              rejects("TypeError", () => first.insertAdjacentHTML("bad", Symbol())) &&
              rejects("TypeError", () => first.insertAdjacentText.call(text, "afterend", "")) &&
              !observer.takeRecords().length, "conversion before syntax checks");
            """#
        )
    }

    @Test func adjacentMarkupUsesTheParentAfterConversionAndInsertsIntoTheTarget() async throws {
        try await check(
            "<table></table><template>original</template>",
            """
            const [table, template] = root.children;
            table.insertAdjacentHTML("beforeend", "<td>one");
            const row = table.firstChild.firstChild;
            row.insertAdjacentHTML("afterend", "<tr><td>two");
            check(row.nextSibling.firstChild.textContent === "two", "table section");
            const fragment = document.createDocumentFragment();
            row.insertAdjacentHTML("beforebegin", {
              toString() { fragment.append(row); return "<b>moved</b>"; }
            });
            check(fragment.firstChild.tagName === "B" && row.previousSibling === fragment.firstChild,
              "converted parent");
            template.insertAdjacentHTML("afterbegin", "<i>new</i>");
            check(template.firstChild.textContent === "new" &&
              template.content.textContent === "original", "template light tree");
            """
        )
    }

    @Test func innerHTMLParsesInTheElementsContext() async throws {
        try await check(
            "<table></table><svg></svg><textarea></textarea><style></style>",
            """
            const [table, svg, area, style] = root.children;
            table.innerHTML = "<td>x";
            check(table.innerHTML === "<tbody><tr><td>x</td></tr></tbody>", "table");
            const row = table.firstChild.firstChild, fragment = document.createDocumentFragment();
            row.outerHTML = {toString() { fragment.append(row); return "<em>new</em>"; }};
            check(fragment.firstChild.tagName === "EM" && !table.firstChild.firstChild, "converted parent");
            table.firstChild.outerHTML = "<tr><td>y";
            check(table.innerHTML === "<tbody><tr><td>y</td></tr></tbody>", "table replacement");
            svg.innerHTML = "<g><path/></g><title><b>x</b></title>";
            check(svg.firstChild.firstChild.namespaceURI === svg.namespaceURI &&
              svg.lastChild.firstChild.namespaceURI === root.namespaceURI, "SVG and integration point");
            area.innerHTML = "&lt;</textarea><b>";
            style.innerHTML = "&lt;</style><b>";
            check(area.textContent === "<</textarea><b>" && style.textContent === "&lt;</style><b>", "text");
            """
        )
    }

    @Test func markupGettersReadTheCurrentLightTreeAndTemplateContents() async throws {
        try await check(
            "<template><!--<&--><input disabled></template>",
            #"""
            const template = root.firstChild, field = template.content.lastChild;
            root.attachShadow({mode: "open", serializable: true}).append("hidden");
            template.append("ignored");
            field.append("ignored");
            field.setAttribute("title", '"<&>\u00a0');
            const contents = '<!--<&--><input disabled="" title="&quot;&lt;&amp;&gt;&nbsp;">';
            check(field.innerHTML === "" && template.innerHTML === contents, "void and template");
            check(root.innerHTML === "<template>" + contents + "</template>", "light tree");
            root.replaceChildren('"<\u0301&>\u00a0');
            check(root.outerHTML === '<section>"&lt;\u0301&amp;&gt;&nbsp;</section>', "text escaping");
            const get = Object.getOwnPropertyDescriptor(Element.prototype, "outerHTML").get;
            check(rejects("TypeError", () => get.call(root.firstChild)), "receiver");
            const xml = document.implementation.createDocument(null, "box");
            const data = xml.createCDATASection("<&");
            root.replaceChildren(data, document.createProcessingInstruction("item", "a&b"),
              document.createProcessingInstruction("empty", ""));
            check(root.innerHTML === "&lt;&amp;<?item a&b?><?empty ?>", "adopted CDATA and instructions");
            const style = document.createElement("style");
            style.append(data);
            check(style.outerHTML === "<style><&</style>", "raw text CDATA");
            template.innerHTML = "<b>item</b>";
            check(template.content.firstChild.ownerDocument === template.content.ownerDocument &&
              template.firstChild.data === "ignored" && template.innerHTML === "<b>item</b>", "inert target");
            """#
        )
    }

    @Test func createElementNSPreservesQualifiedNamesAndDocumentOwnership() async throws {
        try await check(
            "<svg></svg><math></math>",
            """
            const owner = document.implementation.createHTMLDocument();
            const create = Document.prototype.createElementNS;
            const svg = root.firstChild.namespaceURI, html = root.namespaceURI;
            const shape = create.call(owner, svg, "s:linearGradient");
            check(create.length === 2 && shape instanceof SVGElement && shape.ownerDocument === owner &&
              shape.namespaceURI === svg && shape.prefix === "s" && shape.localName === "linearGradient" &&
              shape.tagName === "s:linearGradient" && shape.nodeName === shape.tagName, "SVG names");
            root.append(shape);
            check(shape.ownerDocument === document && shape === root.lastChild &&
              root.getElementsByTagName("s:linearGradient")[0] === shape, "adoption");
            const formula = document.createElementNS(root.children[1].namespaceURI, "mi");
            check(formula instanceof MathMLElement && formula.prefix === null, "MathML");
            const div = document.createElementNS(html, "h:div");
            check(div instanceof HTMLDivElement && div.tagName === "H:DIV" && div.localName === "div" &&
              div.prefix === "h" && document.createElementNS(html, "DIV") instanceof HTMLUnknownElement,
              "HTML case");
            class Item extends HTMLElement {}
            customElements.define("x-item", Item);
            for (const ns of [null, undefined, "", "urn:sample"]) {
              const item = document.createElementNS(ns, "x-item");
              check(Object.getPrototypeOf(item) === Element.prototype && item.namespaceURI === (ns || null) &&
                item.tagName === "x-item" && item.prefix === null, "generic element");
            }
            const custom = document.createElementNS(html, "h:x-item");
            check(custom instanceof Item && custom.prefix === "h", "HTML custom element");
            const frame = document.createElementNS("urn:sample", "iframe");
            check(!("src" in frame) && !("style" in frame) && !("focus" in frame), "generic bindings");
            const style = document.createElementNS(null, "style");
            root.append(style);
            check(!("sheet" in style) && !document.styleSheets.length, "generic style");
            const foreign = document.createElementNS("urn:sample", "x:br");
            style.append("<&");
            foreign.append(shape, style);
            check(foreign.outerHTML === "<x:br><linearGradient></linearGradient><style>&lt;&amp;</style></x:br>",
              "serialized names and foreign text");
            """
        )
    }

    @Test func createElementNSValidatesNamesBeforeNamespaceConstraints() async throws {
        try await check(
            "",
            """
            const create = Document.prototype.createElementNS;
            const xml = "http://www.w3.org/XML/1998/namespace", xmlns = "http://www.w3.org/2000/xmlns/";
            check(rejects("TypeError", () => create.call(root, null, "a")) &&
              rejects("TypeError", () => document.createElementNS("urn:one")), "receiver and arity");
            for (const name of ["", ":a", "a:", "bad prefix:x", "a:1", "a:b/c"])
              check(rejects("InvalidCharacterError", () => document.createElementNS(null, name)), name);
            for (const [ns, name] of [["", "p:a"], ["urn:one", "xml:a"], [xml, "xmlns"],
                                      [xml, "xmlns:a"], [xmlns, "p:a"]])
              check(rejects("NamespaceError", () => document.createElementNS(ns, name)), name);
            check(document.createElementNS(xml, "xml:a").prefix === "xml" &&
              document.createElementNS(xmlns, "xmlns").prefix === null &&
              document.createElementNS(xmlns, "xmlns:a").localName === "a" &&
              document.createElementNS("urn:one", "1:a:b").localName === "a:b", "valid qualified names");
            """
        )
    }

    @Test func parsingHTMLUsesTheCurrentDocumentURLWithoutItsBrowsingContext() async throws {
        try await check(
            "<base href='https://other.test/outer/'>",
            """
            const parser = new DOMParser(), parse = DOMParser.prototype.parseFromString;
            check(parse.length === 2 && parser.parseFromString === parse && rejects("TypeError", () => DOMParser()),
              "interface");
            let order = "";
            const markup = {toString() {order += "s"; return "<p>text";}};
            const type = {toString() {order += "t"; return "text/html; charset=UTF-8";}};
            check(rejects("TypeError", () => parse.call(Object.create(DOMParser.prototype), markup, type)) &&
              rejects("TypeError", () => parser.parseFromString(markup)) && !order, "receiver and arity");
            check(rejects("TypeError", () => parser.parseFromString(markup, type)) && order === "st" &&
              rejects("TypeError", () => parser.parseFromString("", "TEXT/HTML")), "enum conversion");
            for (const xml of ["application/xml", "text/xml", "application/xhtml+xml", "image/svg+xml"]) {
              const parsed = parse.call(parser, "<a/>", xml);
              check(parsed instanceof XMLDocument && parsed.contentType === xml &&
                parsed.documentElement.tagName === "a", "XML parsing");
            }
            history.pushState(null, "", "https://example.org/dir/start#part");
            const a = parser.parseFromString(
              "<!--start--><!DOCTYPE HTML SYSTEM 'about:legacy-compat'><base href='local/'><a id=x href='next'>A &amp; B",
              "text/html");
            const link = a.getElementById("x");
            check(a.URL === document.URL && a.documentURI === a.URL && a.domain === "example.org" &&
              a.defaultView === null && a.readyState === "complete" && a.baseURI === "https://example.org/dir/local/" &&
              link.href === a.baseURI + "next" && link.textContent === "A & B", "document URL and base");
            check(a.firstChild.data === "start" && a.firstChild.nextSibling === a.doctype &&
              a.doctype.name === "html" && a.doctype.systemId === "about:legacy-compat" &&
              a.doctype.ownerDocument === a && link.ownerDocument === a, "ownership");
            const attr = link.getAttributeNode("href");
            check(attr.baseURI === a.baseURI && link.baseURI === a.baseURI, "node base");
            history.pushState(null, "", "https://example.org/second");
            const b = parser.parseFromString(markup, "text/html");
            check(a.URL !== b.URL && b.URL === document.URL && b.baseURI === b.URL &&
              !b.doctype && b.body.firstChild.textContent === "text", "independent snapshots");
            b.body.append(link);
            check(!a.getElementById("x") && b.querySelector("a") === link &&
              link.ownerDocument === b && attr.baseURI === b.URL && link.href === "https://example.org/next", "adoption");
            """
        )
    }

    @Test func timerArgumentKeepsADetachedNodeAliveUntilCancellation() async throws {
        let page = Page(
            html: "<script>let text = document.createTextNode('value');</script>",
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: BrowserSession())
        defer { page.close() }
        let bridge = try #require(page.scripts)
        weak var wrapper: AnyObject?
        weak var node: AnyObject?
        try autoreleasepool {
            if case .object(let object) = try bridge.context.evaluate("text") {
                wrapper = object
                node = try bridge.wrappedNode(from: .object(object))
            }
            try bridge.evaluate("const timer = setTimeout(() => {}, 0, text); text = null")
        }
        bridge.context.collectCycles()
        #expect(wrapper != nil && node != nil)
        try bridge.evaluate("clearTimeout(timer)")
        bridge.context.collectCycles()
        #expect(wrapper == nil)
        #expect(node == nil)
    }

    @Test func onlyReachableNodesKeepTheirWrappers() async throws {
        let page = Page(
            html: """
                <body><div title="sample"><canvas></canvas></div><script>
                  let held = document.querySelector("div");
                  held.value = 1;
                  held.firstChild.getContext("2d").owner = held;
                  held.attributes[0].owner = held;
                  held.firstChild.value = 2;
                  document.body.value = 3;
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: BrowserSession())
        defer { page.close() }
        let bridge = try #require(page.scripts)
        let context = bridge.context
        weak var wrapper: AnyObject?
        weak var node: AnyObject?
        weak var body: AnyObject?
        try autoreleasepool {
            if case .object(let object) = try context.evaluate("document.body") { body = object }
            if case .object(let object) = try context.evaluate("held") {
                wrapper = object
                node = try bridge.wrappedNode(from: .object(object))
            }
            try bridge.evaluate("held.remove(); held.self = held; held.dataset.key = 'a'")
        }
        context.collectCycles()
        try autoreleasepool {
            #expect(body != nil && wrapper != nil && node != nil)
            let result = try context.evaluate("held.value + held.firstChild.value + document.body.value")
            #expect(result.description == "6")
            try bridge.evaluate("document.body.append(held); held = null")
        }
        context.collectCycles()
        try autoreleasepool {
            guard case .object(let object) = try context.evaluate("document.querySelector('div')") else {
                Issue.record("Expected the reinserted element")
                return
            }
            #expect(wrapper === object)
            try bridge.evaluate("let snapshot = document.querySelectorAll('div'); snapshot[0].remove()")
            #expect(try context.evaluate("document.querySelector('div') === null").isTruthy)
        }
        context.collectCycles()
        try autoreleasepool {
            #expect(try context.evaluate("snapshot[0].value").description == "1")
            try bridge.evaluate("let descendant = snapshot[0].firstChild; snapshot = null")
        }
        context.collectCycles()
        try autoreleasepool {
            if case .object(let parent) = try context.evaluate("descendant.parentNode") {
                #expect(parent === wrapper)
            } else {
                Issue.record("A detached child's parent must remain accessible")
            }
            try bridge.evaluate("descendant = null")
        }
        context.collectCycles()
        #expect(wrapper == nil)
        #expect(node == nil)
    }

    @Test(arguments: [
        "document.implementation.createHTMLDocument(\"owner\")",
        "new DOMParser().parseFromString('<title>owner</title>', 'text/html')",
    ])
    func retainedNodeKeepsItsDetachedOwnerUntilPageTeardown(source: String) async throws {
        let page = Page(
            html: """
                <script>
                  const leaf = \(source).createElement("template");
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: BrowserSession())
        let bridge = try #require(page.scripts)
        bridge.context.collectCycles()
        weak var owner: AnyObject?
        try autoreleasepool {
            owner = try bridge.wrappedNode(from: bridge.context.evaluate("leaf.ownerDocument"))
        }
        #expect(try bridge.context.evaluate("leaf.ownerDocument.title").description == "owner")
        #expect(owner != nil)
        page.close()
        #expect(owner == nil)
    }

    @Test func retainedImplementationKeepsItsAssociatedDocument() async throws {
        let page = Page(
            html: """
                <script>
                  const factory = document.implementation.createDocument(null, "tree").implementation;
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: BrowserSession())
        let bridge = try #require(page.scripts)
        bridge.context.collectCycles()
        let same = try bridge.context.evaluate(
            "factory.createDocumentType('x', '', '').ownerDocument.implementation === factory"
        )
        #expect(same.isTruthy)
        page.close()
    }

    @Test func nestedTemplateContentsShareAnInertOwnerUntilAdoption() async throws {
        try await check(
            "<template><i id=a>text</i><template><b></b></template></template>",
            """
            const outer = root.firstChild, fresh = document.createElement("template");
            check(outer instanceof HTMLTemplateElement && fresh instanceof HTMLTemplateElement, "interface");
            const get = Object.getOwnPropertyDescriptor(HTMLTemplateElement.prototype, "content").get;
            const fragment = outer.content, inert = fragment.ownerDocument;
            check(fragment instanceof DocumentFragment && get.call(outer) === fragment &&
              fragment.parentNode === null && !outer.hasChildNodes() && !outer.textContent, "fragment");
            check(rejects("TypeError", () => get.call(root)) &&
              rejects("HierarchyRequestError", () => fragment.append(outer)), "receiver and cycle");
            const item = fragment.getElementById("a"), inner = fragment.querySelector("template");
            check(!document.getElementById("a") && !outer.querySelector("i") && !fragment.querySelector("b") &&
              inner.content.firstElementChild.localName === "b", "scope");
            check(inert instanceof Document && inert !== document && inert.defaultView === null &&
              inert.documentElement === null && fresh.content.ownerDocument === inert &&
              inner.ownerDocument === inert && inner.content.ownerDocument === inert, "owner");
            const id = item.getAttributeNode("id"), attr = inert.createAttribute("title");
            check(inert.createElement("template").content.ownerDocument === inert &&
              inert.createTextNode("").ownerDocument === inert && inert.createDocumentFragment().ownerDocument === inert &&
              id.ownerDocument === inert && attr.ownerDocument === inert, "inert factories");
            item.setAttributeNode(attr);
            item.removeAttribute("title");
            item.remove();
            check(item.ownerDocument === inert && item.firstChild.ownerDocument === inert, "detached");
            root.append(item);
            check(item.ownerDocument === document && item.firstChild.ownerDocument === document &&
              id.ownerDocument === document && attr.ownerDocument === inert &&
              document.getElementById("a") === item, "adopted");
            fresh.content.append(item);
            check(item.ownerDocument === inert && item.getRootNode() === fresh.content, "returned");

            const host = inert.createElement("div"), shadow = host.attachShadow({mode: "closed"});
            shadow.append(item);
            check(shadow.ownerDocument === inert && item.ownerDocument === inert, "inert shadow");
            root.append(host);
            check(shadow.ownerDocument === document && item.ownerDocument === document &&
              item.isConnected, "adopted shadow");
            fresh.content.append(host);
            check(shadow.ownerDocument === inert && item.ownerDocument === inert &&
              !item.isConnected && item.getRootNode({composed:true}) === fresh.content, "returned shadow");
            """
        )
    }

    @Test func namedNodeListsFollowDocumentOrderAndExactAttributeValues() async throws {
        try await check(
            "<div name=A><i name=A></i></div><b id=A name=a></b><svg name=A></svg>",
            #"""
            const find = Document.prototype.getElementsByName;
            check(rejects("TypeError", () => find.call(root, "A")) &&
              rejects("TypeError", () => document.getElementsByName()), "receiver and arity");
            const [host, next, svg] = root.children, child = host.firstChild;
            const list = find.call(document, {toString() { return "A"; }});
            check(list instanceof NodeList && list.length === 2 &&
              list[0] === host && list.item(1) === child, "HTML names only");
            next.setAttribute("name", "A");
            svg.append(child);
            const order = [...list];
            check(order.length === 3 && order[0] === host && order[1] === next && order[2] === child, "move");
            host.attachShadow({mode: "open"}).append(next);
            host.removeAttribute("name");
            check(list.length === 1 && list[0] === child && list.item(1) === null, "tree boundary");
            const other = document.implementation.createHTMLDocument();
            const moved = other.getElementsByName("A");
            other.body.append(child);
            check(!list.length && moved[0] === child, "new document");
            child.setAttribute("name", "\uD800");
            const exact = other.getElementsByName("\uD800");
            check(!moved.length && exact[0] === child &&
              !other.getElementsByName("\uFFFD").length, "UTF-16");
            child.remove();
            check(!exact.length, "removal");
            """#
        )
    }

    @Test func collectionMethodsUseTheirReceiver() async throws {
        try await check(
            "<div id=host></div>",
            """
            const other = document.implementation.createHTMLDocument("");
            const marker = other.createElement("span");
            marker.className = "marker";
            other.body.append(marker);
            const tags = document.getElementsByTagName, classes = document.getElementsByClassName;
            check(tags.call(other, "span")[0] === marker, "document tag receiver");
            check(classes.call(other, "marker")[0] === marker, "document class receiver");
            check(document.getElementsByTagName("span").length === 0, "independent documents");
            const host = document.getElementById("host");
            const child = document.createElement("i");
            child.className = "inside";
            host.append(child);
            const inside = host.getElementsByClassName("inside");
            const items = host.getElementsByTagNameNS("*", "i");
            const named = document.getElementsByName("selected");
            check(host.getElementsByTagName("i")[0] === child && items[0] === child, "element tag receiver");
            check(inside[0] === child && !named.length, "element class receiver");
            child.className = "";
            child.setAttribute("name", "selected");
            check(inside.item(0) === null && named[0] === child, "attribute change");
            host.remove();
            check(!named.length && items.length === 1, "detached scope");
            other.adoptNode(host);
            child.remove();
            document.adoptNode(host);
            check(!items.length, "detached round trip");
            other.body.append(host);
            host.append(marker);
            marker.className = "inside";
            check(inside.length === 1 && inside.item(0) === marker, "adopted scope");
            check(tags.length === 1 && classes.length === 1, "arity");
            check(rejects("TypeError", () => tags.call(document.createTextNode("x"), "i")), "invalid receiver");
            """
        )
    }

    @Test func documentFragmentsHaveIndependentLiveChildrenAndScopedQueries() async throws {
        try await check(
            "<i id=key></i>",
            """
            const fragment = new DocumentFragment(), other = document.createDocumentFragment();
            check(fragment !== other && fragment instanceof DocumentFragment && other instanceof Node &&
              other.constructor === DocumentFragment && Object.getPrototypeOf(DocumentFragment) === Node &&
              fragment.ownerDocument === document && fragment.nodeName === "#document-fragment" &&
              fragment.nodeType === 11 && fragment.nodeType === Node.DOCUMENT_FRAGMENT_NODE, "identity");
            check(!(fragment instanceof Element) && fragment.tagName === undefined &&
              fragment.getElementsByTagName === undefined && fragment.matches === undefined &&
              fragment.remove === undefined && fragment.attributes === undefined, "fragment interface");
            check(rejects("TypeError", () => DocumentFragment()) &&
              rejects("TypeError", () => DocumentFragment.prototype.append.call(root, "wrong")) &&
              rejects("TypeError", () => document.createDocumentFragment.call(fragment)), "receiver");
            const children = fragment.children, list = fragment.childNodes;
            const a = document.createElement("i"), b = document.createElement("b");
            b.id = "key";
            a.append(b);
            fragment.append("start", a);
            const found = fragment.querySelectorAll("i > b");
            check(children === fragment.children && children[0] === a && fragment.childElementCount === 1 &&
              list[0].nodeType === 3 && fragment.textContent === "start" && b.getRootNode() === fragment &&
              fragment.getElementById("key") === b && document.getElementById("key") === root.firstChild &&
              fragment.querySelector("#key") === b && found[0] === b, "scoped query");
            check(other.appendChild(fragment) === fragment && !children.length && !list.length &&
              fragment.getElementById("key") === null && found[0] === b &&
              other.firstElementChild === a && b.getRootNode() === other, "moving a fragment");
            """
        )
    }

    @Test func scriptElementsHaveRealmPrototypesAndResolveLiveSources() async throws {
        try await check(
            "<script type=text/plain src=a.js>one</script><svg><script type=text/plain></script></svg>",
            """
            const parsed = root.firstChild, foreign = root.lastChild.firstChild;
            const Script = HTMLScriptElement, proto = Script.prototype;
            check(parsed instanceof Script && parsed === document.querySelector("script") &&
              parsed.ownerDocument === document && parsed.constructor === Script &&
              Object.getPrototypeOf(proto) === HTMLElement.prototype &&
              Object.getPrototypeOf(Script) === HTMLElement && !(foreign instanceof Script) &&
              foreign instanceof SVGElement && foreign.src === undefined, "interfaces");
            const src = Object.getOwnPropertyDescriptor(proto, "src");
            check(rejects("TypeError", () => new Script()) && rejects("TypeError", () => Script()) &&
              rejects("TypeError", () => src.get.call(foreign)) &&
              rejects("TypeError", () => src.set.call(root, "file")), "receivers");
            check(Script.supports("classic") && Script.supports("module") && Script.supports("importmap") &&
              !Script.supports("Module") && !Script.supports("Importmap") &&
              !Script.supports("text/javascript") && rejects("TypeError", () => Script.supports()), "types");
            window.HTMLScriptElement = null;
            const dynamic = document.createElement("SCRIPT");
            check(dynamic instanceof Script && dynamic.src === "" && parsed.src === "https://example.org/a.js" &&
              parsed.getAttribute("src") === "a.js", "source");
            const base = document.createElement("base");
            base.setAttribute("href", "/lib/");
            document.head.append(base);
            dynamic.src = {toString() { return "a b.js"; }};
            check(dynamic.getAttribute("src") === "a b.js" && dynamic.src === "https://example.org/lib/a%20b.js" &&
              parsed.src === "https://example.org/lib/a.js", "base");
            """
        )
    }

    @Test func scriptElementsReflectMarkupAndDynamicAsyncState() async throws {
        try await check(
            "<script type=text/plain defer crossorigin=invalid></script>",
            """
            const parsed = root.firstChild, s = document.createElement("script");
            check(parsed.type === "text/plain" && parsed.defer && parsed.async && !document.currentScript.async &&
              parsed.crossOrigin === "anonymous" && s.crossOrigin === null && s.async &&
              !s.hasAttribute("async") && s.fetchPriority === "auto", "initial");
            s.setAttribute("ASYNC", "false");
            s.removeAttribute("async");
            check(!s.async, "async removed");
            const observer = new MutationObserver(() => {});
            observer.observe(s, {attributes: true});
            s.type = "module";
            s.integrity = "value";
            s.noModule = true;
            s.defer = true;
            s.async = true;
            check(observer.takeRecords().map(r => r.attributeName).join() === "type,integrity,nomodule,defer,async" &&
              s.getAttribute("nomodule") === "" && s.type === "module" && s.integrity === "value", "records");
            s.noModule = s.defer = s.async = false;
            s.crossOrigin = "USE-CREDENTIALS";
            s.referrerPolicy = "ORIGIN";
            s.fetchPriority = "High";
            check(!s.hasAttribute("defer") && !s.noModule && !s.async && s.crossOrigin === "use-credentials" &&
              s.getAttribute("crossorigin") === "USE-CREDENTIALS" && s.referrerPolicy === "origin" &&
              s.fetchPriority === "high", "reflections");
            s.crossOrigin = null;
            s.setAttribute("referrerpolicy", "unknown");
            const tokens = s.blocking;
            s.blocking = "render render";
            check(s.crossOrigin === null && !s.hasAttribute("crossorigin") && s.referrerPolicy === "" &&
              tokens === s.blocking && tokens.length === 1 && tokens.supports("render"), "tokens");
            tokens.remove("render");
            check(s.getAttribute("blocking") === "", "token write");
            """
        )
    }

    @Test func innerTextReplacesChildrenBeforeAnIncrementalUpdate() async throws {
        try await check(
            "<span>alpha</span>",
            """
            const label = root.firstChild, original = label.firstChild;
            label.innerText = "";
            label.appendChild(document.createTextNode("alpha"));
            check(original.parentNode === null && label.childNodes.length === 1 &&
              label.textContent === "alpha" && !Object.hasOwn(label, "innerText"), "clear before append");
            label.append("alpha");
            check(label.textContent === "alphaalpha" && label.childNodes.length === 2, "explicit repetition");
            label.innerText = "ab\\r\\nc\\rd\\n\\n";
            check(label.innerHTML === "ab<br>c<br>d<br><br>" && label.innerText === "ab\\nc\\nd\\n\\n", "breaks");
            label.innerText = null;
            check(!label.hasChildNodes(), "legacy null");
            label.innerText = undefined;
            check(label.textContent === "undefined", "conversion");
            """
        )
    }

    @Test func innerTextUsesRenderedTextAndFallsBackWhenDetached() async throws {
        try await check(
            "<span> a   b </span><span hidden>hide</span><div>c</div><div>d<br>e</div><style>i {}</style><script type=data>f</script>",
            """
            check(root.innerText === "a b\\nc\\nd\\ne", "rendered");
            check(["script", "style"].every(tag =>
              getComputedStyle(root.querySelector(tag)).display === "none"), "metadata is hidden");
            const label = root.firstChild;
            root.style.cssText = "--case: uppercase; text-transform: var(--case)";
            check(label.innerText === "A B", "inherited transform");
            root.hidden = true;
            check(label.innerText === " a   b ", "hidden ancestor");
            root.hidden = false;
            root.style.setProperty("--case", "lowercase");
            check(label.innerText === "a b", "updated inherited transform");
            root.style.setProperty("--case", "capitalize");
            label.firstChild.after("c d");
            label.lastChild.before(document.createElement("b"));
            label.children[0].textContent = "x";
            check(label.innerText === "A B Xc D", "capitals start words across elements");
            label.innerHTML = "<div style='display:flex'><i>a</i><b>b</b>c<u style='display:contents'>d<i>e</i></u></div>";
            check(label.innerText === "A\\nB\\nCd\\nE", "items of a flex container are blocks");
            label.replaceChildren(" a   b ");
            root.remove();
            check(root.innerText === " a   b hidecdei {}f", "detached");
            """
        )
    }

    @Test func scriptElementsReadOnlyDirectTextForScriptSource() async throws {
        try await check(
            "<script type=text/plain>one</script>",
            """
            const s = root.firstChild, nested = document.createElement("i");
            nested.textContent = "skip";
            s.append(nested, "two");
            check(s.text === "onetwo" && s.textContent === "oneskiptwo", "child text");
            s.text = {toString() { return "three"; }};
            check(s.childNodes.length === 1 && s.firstChild.nodeValue === "three", "replace");
            s.innerText = "a\\r\\nb";
            check(s.children[0].localName === "br" && s.text === "ab", "break");
            s.textContent = null;
            check(!s.firstChild && s.text === "", "clear");
            """
        )
    }

    @Test func customElementUpgradesKeepIdentityAndInitializeFieldsOnce() async throws {
        try await check(
            "<x-item data-v=1></x-item>",
            """
            const parsed = root.firstChild, loose = document.createElement("x-item");
            const shadow = root.attachShadow({mode: "closed"});
            const inside = document.createElement("x-item");
            shadow.append(inside);
            let log = [];
            class Item extends HTMLElement {
              #value = 7;
              constructor() { super(); log.push(this); }
              read() { return this.#value; }
              static get observedAttributes() { return ["data-v"]; }
              attributeChangedCallback(name, before, after) { log.push(name, before, after); }
              disconnectedCallback() { log.push("disconnected"); }
              connectedCallback() { log.push("connected"); }
            }
            check(window.customElements instanceof CustomElementRegistry &&
              customElements.get("x-item") === undefined, "empty registry");
            customElements.define("x-item", Item);
            check(customElements.get("x-item") === Item && customElements.getName(Item) === "x-item" &&
              parsed === root.firstChild && parsed instanceof Item && parsed instanceof HTMLElement &&
              parsed.read() === 7 && inside === log[0] && log[1] === "connected" && log[2] === parsed &&
              log.slice(3).join() === "data-v,,1,connected", "upgrade order");
            check(!(loose instanceof Item), "detached");
            customElements.upgrade(loose);
            customElements.upgrade(loose);
            check(log.length === 8 && loose.read() === 7 && log[7] === loose, "explicit upgrade");
            const created = document.createElement("X-Item"), direct = new Item();
            check(created instanceof Item && created.read() === 7 && created.ownerDocument === document &&
              created.localName === "x-item" && direct.tagName === "X-ITEM" &&
              direct.constructor === Item && direct !== created, "construction");
            root.append(created);
            created.remove();
            check(log[10] === "connected" && log[11] === "disconnected", "insertion and removal");
            log = [];
            const observer = new MutationObserver(() => {});
            observer.observe(parsed, {attributeOldValue:true});
            check(parsed.toggleAttribute("DATA-V", "yes") === true && parsed.dataset.v === "1" &&
              !parsed.toggleAttribute("data-v") && !parsed.toggleAttribute("data-v", 0) &&
              parsed.toggleAttribute("data-v", true) && parsed.dataset.v === "", "toggle and force");
            const records = observer.takeRecords();
            check(log.length === 6 && log[0] === "data-v" && log[1] === "1" && log[2] === null &&
              log[4] === null && log[5] === "" && records.length === 2 &&
              records[0].oldValue === "1" && records[1].oldValue === null, "toggle reactions");
            log = [];
            parsed.outerHTML = "<x-item></x-item>";
            check(log[0] === "disconnected" && log[1] === root.firstChild && log[2] === "connected",
              "replacement reactions");
            """
        )
    }

    @Test func customRegistryRejectsInvalidNamesAndDuplicateDefinitions() async throws {
        try await check(
            "",
            """
            class Item extends HTMLElement {}
            check(rejects("TypeError", () => new HTMLElement()) &&
              rejects("TypeError", () => new Item()) &&
              rejects("TypeError", () => customElements.define("x-test", () => {})) &&
              rejects("TypeError", () => customElements.get.call({}, "x-test")), "constructors");
            for (const name of ["item", "Upper-name", "font-face", "1-b", "a- b"])
              check(rejects("SyntaxError", () => customElements.define(name, Item)), name);
            class Unrelated {}
            customElements.define("x-plain", Unrelated);
            const plain = Reflect.construct(HTMLElement, [], Unrelated);
            check(plain instanceof Unrelated && plain.nodeName === undefined &&
              plain.localName === undefined, "prototype selection");
            class Invalid extends HTMLElement { get connectedCallback() { return 1; } }
            check(rejects("TypeError", () => customElements.define("x-test", Invalid)), "bad callback");
            customElements.define("x-test", Item);
            check(rejects("NotSupportedError", () => customElements.define("x-test", class {})) &&
              rejects("NotSupportedError", () => customElements.define("x-other", Item)) &&
              customElements.get("x-test") === Item && customElements.get("x-other") === undefined,
              "duplicate");
            """
        )
    }

    @Test func slotAssignmentFollowsTreeOrderWithoutMovingNodes() async throws {
        try await check(
            "<b slot=lead></b>plain<!--ignored-->",
            """
            const item = root.firstChild, text = item.nextSibling;
            const outer = root.attachShadow({mode:"open"});
            const host = document.createElement("div");
            const named = document.createElement("slot"), other = document.createElement("slot");
            const plain = document.createElement("slot");
            named.name = other.name = "lead";
            other.append("fallback");
            host.append(named, other, plain);
            outer.append(host);
            const inner = host.attachShadow({mode:"closed"});
            const all = document.createElement("slot");
            inner.append(all);
            check(item.assignedSlot === named && text.assignedSlot === plain &&
              named.assignedSlot === null && named.assignedElements()[0] === item &&
              item.parentNode === root && !outer.contains(item), "assignment and visibility");
            const flat = all.assignedNodes({flatten:true});
            check(flat.length === 3 && flat[0] === item && flat[1] === other.firstChild &&
              flat[2] === text && all.assignedElements({flatten:true}).length === 1, "flatten");
            named.remove();
            check(item.assignedSlot === other && named.assignedNodes().length === 0, "tree order");
            item.slot = "";
            check(item.assignedSlot === plain && plain.assignedNodes().length === 2 &&
              other.assignedNodes().length === 0, "live reassignment");
            const destination = document.implementation.createHTMLDocument("");
            destination.body.append(root);
            plain.remove();
            check(text.assignedSlot === null, "removed slot after adoption");
            outer.append(plain);
            check(text.assignedSlot === plain, "new slot after adoption");
            """
        )
    }

    @Test func projectedLinksAndFallbacksParticipateInFocusOrder() async throws {
        let page = Page(
            html: """
                <section><a href="first">one</a><a href="missing" slot="absent">two</a></section>
                <script>
                  const host = document.querySelector("section"), root = host.attachShadow({mode:"open"});
                  const slot = document.createElement("slot"), fallback = document.createElement("a");
                  fallback.setAttribute("href", "fallback");
                  fallback.append("three");
                  slot.append(fallback);
                  root.append(slot);
                  const other = document.createElement("slot");
                  other.setAttribute("name", "visible");
                  root.append(other);
                  const item = host.firstChild;
                  document.title = "";
                  root.addEventListener("slotchange", e => {
                    if (e.bubbles) document.title += e.target === slot ? "D" : "N";
                  });
                  new MutationObserver(() => { document.title += "M" }).observe(item, {attributes:true});
                  item.setAttribute("slot", "absent");
                  item.setAttribute("slot", "visible");
                  item.focus();
                  if (document.activeElement === item) document.title += "F";
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        try await page.prepare(session: BrowserSession())
        let layout = page.layout(viewport: CGSize(width: 300, height: 100))
        #expect(page.title == "FMDN")
        #expect(layout.focusTargets.compactMap(\.href) == ["fallback", "first"])
        #expect(layout.links.map(\.href) == ["fallback", "first"])
    }

    @Test func shadowRootAccessReflectsHostEligibilityAndMode() async throws {
        try await check(
            "<input><svg><foreignObject></foreignObject></svg>",
            """
            const attach = Element.prototype.attachShadow;
            check(attach.length === 1 && root.shadowRoot === null &&
              Object.getPrototypeOf(ShadowRoot) === DocumentFragment &&
              rejects("TypeError", () => new ShadowRoot()) &&
              rejects("TypeError", () => attach.call(document, {mode: "open"})), "interface");
            for (const init of [undefined, null, {}, {mode: "Open"}, {mode: "closed", slotAssignment: "other"}])
              check(rejects("TypeError", () => root.attachShadow(init)), "invalid options");
            for (const host of [root.firstChild, root.lastChild, document.createElement("font-face"),
                                document.createElement("a"), document.createElement("template")])
              check(rejects("NotSupportedError", () => host.attachShadow({mode: "open"})) &&
                host.shadowRoot === null, "invalid host");
            const custom = document.createElement("a-panel");
            const closed = attach.call(custom, {mode: {toString() {return "closed";}},
              delegatesFocus: true, slotAssignment: "manual", serializable: true, clonable: true});
            check(closed.host === custom && closed.mode === "closed" && custom.shadowRoot === null &&
              closed.slotAssignment === "manual" && closed.delegatesFocus && closed.serializable &&
              closed.clonable && rejects("NotSupportedError", () => custom.attachShadow({mode: "open"})),
              "closed root");
            const initial = window.ShadowRoot;
            window.ShadowRoot = null;
            const open = root.attachShadow({mode: "open"});
            check(open instanceof initial && open instanceof DocumentFragment && open.constructor === initial &&
              open === root.shadowRoot && open.mode === "open" && open.host === root &&
              !open.delegatesFocus && open.slotAssignment === "named" && !open.serializable &&
              !open.clonable && rejects("NotSupportedError", () => root.attachShadow({mode: "open"})),
              "open root");
            """
        )
    }

    @Test func shadowTreesKeepQueriesSeparateAndTraverseHostsOnlyWhenComposed() async throws {
        try await check(
            "<i></i>",
            """
            const outer = root.attachShadow({mode: "open"}), inner = document.createElement("div");
            outer.append(inner);
            const closed = inner.attachShadow({mode: "closed"}), item = document.createElement("b");
            item.id = "inside";
            closed.append(item);
            check(root.childNodes.length === 1 && outer.parentNode === null && outer.nodeType === 11 &&
              closed.getElementById("inside") === item && closed.querySelector("b") === item &&
              !document.getElementById("inside") && !root.querySelector("div") && !outer.querySelector("b") &&
              item.closest("div") === null && !closed.querySelector("div b"), "boundaries");
            check(inner.getRootNode() === outer && item.getRootNode() === closed &&
              item.getRootNode({composed: true}) === document && closed.isConnected && item.isConnected,
              "nested shadow roots");
            check(rejects("HierarchyRequestError", () => closed.append(root)) &&
              rejects("HierarchyRequestError", () => item.appendChild(inner)) &&
              rejects("HierarchyRequestError", () => item.insertBefore(outer, null)) &&
              root.isConnected && outer.firstChild === inner && closed.firstChild === item, "cycle");
            const fragment = document.createDocumentFragment();
            check(item.getRootNode({get composed() { fragment.append(root); return true; }}) === fragment &&
              !item.isConnected && closed.getRootNode({composed: true}) === fragment &&
              closed.getRootNode({composed: false}) === closed, "detached host");
            check(rejects("HierarchyRequestError", () => closed.replaceChildren(fragment)) &&
              fragment.firstChild === root && closed.firstChild === item, "fragment cycle");
            """
        )
    }

    @Test func insertingAFragmentGroupsRemovalAndAdditionWithSiblingBoundaries() async throws {
        try await check(
            "<i></i><b></b>",
            """
            const f = document.createDocumentFragment(), left = root.firstChild, right = root.lastChild;
            const item = document.createElement("em");
            f.append(item, "text");
            const text = f.lastChild;
            const observer = new MutationObserver(() => {});
            observer.observe(f, { childList: true, subtree: true, attributes: true });
            observer.observe(root, { childList: true });
            check(root.insertBefore(f, right) === f && f.parentNode === null && !f.firstChild &&
              left.nextSibling === item && item.nextSibling === text && right.previousSibling === text, "move");
            item.id = "moved";
            const records = observer.takeRecords(), removed = records[0], added = records[1];
            check(records.length === 3 && removed.target === f && removed.removedNodes.length === 2 &&
              removed.removedNodes[0] === item && removed.removedNodes[1] === text &&
              removed.previousSibling === null && removed.nextSibling === null &&
              added.target === root && added.addedNodes.length === 2 && added.addedNodes[0] === item &&
              added.addedNodes[1] === text && added.previousSibling === left && added.nextSibling === right &&
              records[2].target === item && records[2].type === "attributes", "grouped records");
            check(root.appendChild(f) === f && !observer.takeRecords().length, "empty fragment");
            f.append(item, text);
            root.replaceChildren(text, f, left, f);
            check(root.childNodes.length === 3 && root.firstChild === text && text.nextSibling === item &&
              root.lastChild === left && !f.firstChild, "repeated fragment and direct child");
            """
        )
    }

    @Test func invalidFragmentInsertionDoesNotDetachAnyChildren() async throws {
        try await check(
            "<i></i>",
            """
            const f = new DocumentFragment(), a = document.createElement("aside");
            const b = document.createElement("b"), nested = document.createElement("span");
            a.append(nested);
            f.append(a, b);
            const observer = new MutationObserver(() => {});
            observer.observe(f, { childList: true, subtree: true });
            observer.observe(document, { childList: true, subtree: true });
            const html = document.documentElement;
            check(rejects("HierarchyRequestError", () => document.replaceChildren(f)) &&
              rejects("HierarchyRequestError", () => document.replaceChild(f, html)) &&
              rejects("NotFoundError", () => root.replaceChild(f, nested)) &&
              rejects("HierarchyRequestError", () => nested.appendChild(f)) &&
              rejects("HierarchyRequestError", () => f.appendChild(f)) &&
              rejects("NotFoundError", () => root.insertBefore(f, a)) &&
              rejects("HierarchyRequestError", () => document.append(root.firstChild, f)), "invalid tree");
            check(f.firstChild === a && a.nextSibling === b && nested.parentNode === a &&
              document.documentElement === html && root.firstChild && !observer.takeRecords().length, "atomic");
            f.replaceChildren("text");
            check(rejects("HierarchyRequestError", () => document.replaceChildren(f)) &&
              rejects("HierarchyRequestError", () => f.firstChild.appendChild(new DocumentFragment())) &&
              f.textContent === "text", "character data");
            f.replaceChildren(a);
            check(rejects("HierarchyRequestError", () => document.appendChild(f)) && f.firstChild === a,
              "existing document element");
            document.replaceChildren(f);
            const moved = document.documentElement === a && !f.firstChild;
            document.replaceChildren(html);
            check(moved, "valid replacement");
            """
        )
    }

    @Test func prependUsesTheFirstChildRemainingAfterConversionAndMoves() async throws {
        try await check(
            "<i></i><b></b><u></u>",
            """
            const [a, b] = root.children, fragment = document.createDocumentFragment();
            const observer = new MutationObserver(() => {});
            observer.observe(root, {childList: true});
            check(root.prepend() === undefined && !observer.takeRecords().length, "no arguments");
            fragment.prepend("tail");
            const marker = document.createComment("here");
            root.prepend(a, b, {toString() { root.insertBefore(marker, a); return "text"; }}, a, fragment);
            check(root.innerHTML === "<b></b>text<i></i>tail<!--here--><u></u>" && !fragment.firstChild, "order");
            observer.takeRecords();
            root.prepend(a, b, a);
            const records = observer.takeRecords(), added = records[records.length - 1];
            check(root.firstChild === b && b.nextSibling === a && added.previousSibling === null &&
              added.nextSibling.data === "text" && added.addedNodes[1] === a, "remaining sibling");
            const doc = document.implementation.createHTMLDocument(), html = doc.documentElement;
            check(rejects("HierarchyRequestError", () => doc.prepend(marker, doc.doctype)) &&
              marker.parentNode === root, "doctype cannot enter the temporary fragment");
            doc.doctype.remove();
            doc.prepend(marker, html);
            check(doc.firstChild === marker && marker.ownerDocument === doc && doc.documentElement === html,
              "moving the document element");
            """
        )
    }

    @Test func replacingChildrenMovesNodesAndGroupsTheDestinationMutation() async throws {
        try await check(
            "<i></i><div>old<b></b></div>",
            """
            const item = root.firstChild, target = root.lastChild;
            const old = target.firstChild, oldElement = target.lastChild, list = target.childNodes;
            const observer = new MutationObserver(() => {});
            observer.observe(root, { childList: true, subtree: true });
            const result = target.replaceChildren(item, null, { toString() { return 'a'; } }, item, '');
            check(result === undefined && list.length === 4 && list[0].data === 'null' &&
              list[1].data === 'a' && list[2] === item && list[3].data === '', "conversion and order");
            const records = observer.takeRecords(), change = records[1];
            check(records.length === 2 && records[0].target === root && records[0].removedNodes[0] === item &&
              change.target === target && change.addedNodes.length === 4 && change.addedNodes[2] === item &&
              change.removedNodes.length === 2 && change.removedNodes[0] === old && change.removedNodes[1] === oldElement &&
              change.previousSibling === null && change.nextSibling === null, "move and replacement");
            target.replaceChildren(item);
            const reuse = observer.takeRecords();
            check(reuse.length === 1 && reuse[0].removedNodes[2] === item && reuse[0].addedNodes[0] === item &&
              item.parentNode === target && list.length === 1, "single existing child");
            target.replaceChildren();
            target.replaceChildren();
            check(observer.takeRecords().length === 1 && item.parentNode === null && !list.length, "clear");
            """
        )
    }

    @Test func replacingChildrenValidatesConversionHierarchyAndDocumentRoots() async throws {
        try await check(
            "old",
            """
            const html = document.documentElement, text = root.firstChild, next = document.createElement('main');
            check(text.replaceChildren === undefined &&
              rejects('TypeError', () => Element.prototype.replaceChildren.call(text)), "receiver");
            check(rejects('TypeError', () => Element.prototype.prepend.call(document, text)) &&
              rejects('HierarchyRequestError', () => document.prepend(text, next)) &&
              root.firstChild === text && !next.parentNode, "invalid prepend");
            check(rejects('TypeError', () => root.replaceChildren(text, Symbol())) &&
              rejects('HierarchyRequestError', () => root.replaceChildren(html)) &&
              root.firstChild === text, "unchanged after conversion or cycle error");
            check(rejects('HierarchyRequestError', () => document.replaceChildren('text')) &&
              rejects('HierarchyRequestError', () => document.replaceChildren(next, document.createElement('p'))) &&
              document.documentElement === html, "invalid document children");
            document.replaceChildren(next);
            const replaced = document.documentElement === next && html.parentNode === null;
            document.replaceChildren(html);
            check(replaced && next.parentNode === null, "replace document element");
            """
        )
    }

    @Test func childNodeMethodsUseTheNearestSiblingThatStaysInPlace() async throws {
        try await check(
            "a<i></i><!--b--><u></u>z",
            """
            const [text, left, note, right, end] = root.childNodes;
            const fragment = new DocumentFragment();
            fragment.append("x", document.createElement("b"));
            text.after(fragment);
            check(!fragment.firstChild && root.innerHTML === "ax<b></b><i></i><!--b--><u></u>z", "fragment");
            note.before(note, left);
            check(note.nextSibling === left && left.nextSibling === right, "moving the receiver");
            note.after(right, left, 3);
            check(root.innerHTML === "ax<b></b><!--b--><u></u><i></i>3z", "moving both next siblings");
            const observer = new MutationObserver(() => {});
            observer.observe(root, {childList: true});
            right.replaceWith("y", end);
            const changes = observer.takeRecords();
            check(changes.length === 2 && changes[1].removedNodes[0] === right &&
              changes[1].addedNodes[1] === end && changes[1].previousSibling === note &&
              changes[1].nextSibling === left, "combined replacement");
            note.replaceWith(end, note);
            check(root.innerHTML === "ax<b></b>z<!--b-->y<i></i>3", "reinserting the receiver");
            note.replaceWith();
            check(!note.parentNode && end.nextSibling.data === "y", "empty replacement");
            observer.takeRecords();
            const following = end.nextSibling;
            following.replaceWith(end);
            const moved = observer.takeRecords();
            check(moved.length === 2 && moved[0].nextSibling === following && moved[1].previousSibling === end &&
              moved[1].removedNodes[0] === following, "adopt the sibling before removing the target");
            """
        )
    }

    @Test func childNodeMethodsValidateReceiversAndConvertBeforeCheckingTheParent() async throws {
        try await check(
            "text",
            """
            const text = root.firstChild, loose = document.createElement("i");
            const doc = document.implementation.createHTMLDocument();
            const type = doc.doctype;
            for (const name of ["before", "after", "replaceWith", "remove"]) {
              for (const [proto, node, wrong] of [[Element.prototype, loose, text],
                [CharacterData.prototype, text, type], [DocumentType.prototype, type, loose]]) {
                const method = proto[name];
                check(method.length === 0 && node[name] === method && proto[Symbol.unscopables][name] &&
                  rejects("TypeError", () => method.call(wrong)), name + " receiver");
              }
            }
            loose.before(text, "x");
            check(text.parentNode === root && rejects("TypeError", () => loose.after(Symbol())), "detached");
            loose.after({toString() { root.append(loose); return "tail"; }});
            check(loose.nextSibling.data === "tail", "reentrant conversion");
            check(rejects("HierarchyRequestError", () => type.before("text")) &&
              rejects("HierarchyRequestError", () => loose.replaceWith(root)), "hierarchy");
            type.replaceWith(document.createComment("ok"), doc.documentElement);
            check(doc.firstChild.data === "ok" && doc.lastChild === doc.documentElement, "document order");
            """
        )
    }

    @Test func walkerSkipsWrappersAndPrunesRejectedSubtreesInBothDirections() async throws {
        try await check(
            "<i><b></b></i><s><u></u></s><em></em>",
            """
            const group = root.firstChild, leaf = group.firstChild, end = root.lastChild;
            const filter = node => node === group ? NodeFilter.FILTER_SKIP :
              node === group.nextSibling ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT;
            const w = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT, filter);
            check(w instanceof TreeWalker && w.root === root && w.currentNode === root && w.filter === filter, "initial");
            check(w.previousNode() === null && w.nextSibling() === null && w.parentNode() === null, "root");
            check(w.firstChild() === leaf && w.nextSibling() === end && w.previousSibling() === leaf, "siblings");
            check(w.parentNode() === root && w.lastChild() === end && w.nextNode() === null, "boundary");
            check(w.previousNode() === leaf && w.previousNode() === root, "backward");
            check(w.nextNode() === leaf && w.nextNode() === end, "forward");
            root.remove();
            check(w.previousNode() === leaf, "detached tree");
            const outside = document.createElement("aside");
            outside.append(leaf, root);
            w.currentNode = outside;
            check(w.nextNode() === leaf && w.nextNode() === root && w.previousNode() === null, "reenter root");
            """
        )
    }

    @Test func iteratorReversesAcrossMaskedNodesWithoutPruning() async throws {
        try await check(
            "<b>one</b><!--two-->three",
            """
            const text = root.firstChild.firstChild, note = root.lastChild.previousSibling;
            const mask = NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_COMMENT | NodeFilter.SHOW_TEXT;
            const it = document.createNodeIterator(root, mask, n => n.nodeType === 1 ? 2 : 65537);
            check(it instanceof NodeIterator && it.root === root && it.whatToShow === 133, "mask");
            check(it.previousNode() === null && it.referenceNode === root && it.pointerBeforeReferenceNode, "initial");
            check(it.nextNode() === text && !it.pointerBeforeReferenceNode, "reject parent");
            check(it.previousNode() === text && it.pointerBeforeReferenceNode && it.previousNode() === null, "reverse");
            it.detach();
            check(it.nextNode() === text && it.nextNode() === note && it.nextNode() === root.lastChild, "forward");
            check(it.nextNode() === null && it.referenceNode === root.lastChild && !it.pointerBeforeReferenceNode, "end");
            check(it.previousNode() === root.lastChild && it.previousNode() === note && it.previousNode() === text, "back");
            const doc = document.createNodeIterator(document, NodeFilter.SHOW_DOCUMENT);
            check(doc.nextNode() === document && doc.nextNode() === null && doc.filter === null, "document");
            """
        )
    }

    @Test func removingNodesAdjustsTheReferenceAndInFlightCandidate() async throws {
        try await check(
            "<i>a</i><b>b</b>c",
            """
            const first = root.firstChild, middle = first.nextSibling, last = root.lastChild;
            const it = document.createNodeIterator(root, undefined, node => {
              if (node === middle) {
                check(it.referenceNode === first.firstChild, "candidate not yet accepted");
                middle.remove();
              }
              return 1;
            });
            check(it.whatToShow === NodeFilter.SHOW_ALL && it.nextNode() === root, "defaults");
            check(it.nextNode() === first && it.nextNode() === first.firstChild && it.nextNode() === middle, "removed");
            check(it.referenceNode === first.firstChild && it.nextNode() === last, "resumed");
            check(it.previousNode() === last && it.previousNode() === first.firstChild, "before subtree");
            middle.append(first);
            check(it.referenceNode === last && it.pointerBeforeReferenceNode, "following position");
            root.textContent = "new";
            check(it.referenceNode === root && !it.pointerBeforeReferenceNode && it.nextNode() === root.firstChild, "replace");
            root.append(middle);
            let backwards = false;
            const reverse = document.createNodeIterator(root, NodeFilter.SHOW_TEXT, node => {
              if (backwards) middle.remove();
              return 1;
            });
            while (reverse.nextNode()) {}
            backwards = true;
            check(reverse.previousNode() === first.firstChild, "removed descendant");
            check(reverse.referenceNode === root.firstChild && !reverse.pointerBeforeReferenceNode, "fallback");
            """
        )
    }

    @Test func filtersAreLazyAndRecoverAfterExceptions() async throws {
        try await check(
            "<i>word</i>",
            """
            function caught(fn) { try { fn(); } catch (error) { return error; } }
            const filter = {};
            const w = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, filter);
            check(caught(() => w.nextNode()) instanceof TypeError && w.currentNode === root, "missing method");
            filter.acceptNode = function(node) {
              check(this === filter && node === root.firstChild.firstChild, "receiver and mask");
              throw filter;
            };
            check(caught(() => w.nextNode()) === filter && w.currentNode === root, "exception identity");
            filter.acceptNode = () => w.nextNode();
            check(caught(() => w.nextNode()).name === 'InvalidStateError', "recursion");
            filter.acceptNode = () => 1;
            check(w.firstChild() === root.firstChild.firstChild, "recovered");
            check(caught(() => { w.currentNode = null; }) instanceof TypeError, "current");
            check(caught(() => document.createNodeIterator({})) instanceof TypeError, "root");
            check(caught(() => document.createTreeWalker(root, 1, 42)) instanceof TypeError, "filter");
            """
        )
    }

    @Test func compareDocumentPositionFollowsTreeAndAttributeOrder() async throws {
        try await check(
            "<div a=1 b=2><i></i><!--c--></div>",
            """
            const parent = root.firstChild, child = parent.firstChild, comment = parent.lastChild;
            const detached = document.createElement("x");
            const shadow = parent.attachShadow({mode: "closed"});
            const inShadow = document.createElement("y");
            shadow.append(inShadow);
            check(Node.prototype.compareDocumentPosition.length === 1 &&
              Node.DOCUMENT_POSITION_DISCONNECTED === 1 && Node.DOCUMENT_POSITION_PRECEDING === 2 &&
              Node.DOCUMENT_POSITION_FOLLOWING === 4 && Node.DOCUMENT_POSITION_CONTAINS === 8 &&
              Node.DOCUMENT_POSITION_CONTAINED_BY === 16 &&
              Node.DOCUMENT_POSITION_IMPLEMENTATION_SPECIFIC === 32, "constants");
            check(parent.compareDocumentPosition(parent) === 0, "self");
            check(parent.compareDocumentPosition(child) === 20 && child.compareDocumentPosition(parent) === 10,
              "containment");
            check(child.compareDocumentPosition(comment) === 4 && comment.compareDocumentPosition(child) === 2,
              "tree order");
            check((parent.compareDocumentPosition(detached) & 33) === 33 &&
              (detached.compareDocumentPosition(parent) & 33) === 33 &&
              ((parent.compareDocumentPosition(detached) ^ detached.compareDocumentPosition(parent)) & 6) === 6,
              "disconnected consistency");
            const a = parent.attributes[0], b = parent.attributes[1];
            check(a.compareDocumentPosition(a) === 0 && a.compareDocumentPosition(b) === 36 &&
              b.compareDocumentPosition(a) === 34, "attribute order");
            check(parent.compareDocumentPosition(a) === 20 && a.compareDocumentPosition(parent) === 10,
              "attribute and element");
            check(child.compareDocumentPosition(a) === 2 && a.compareDocumentPosition(child) === 4,
              "attribute precedes element children");
            const nested = child.appendChild(document.createElement("span"));
            check(nested.compareDocumentPosition(comment) === 4 &&
              comment.compareDocumentPosition(nested) === 2, "different depths");
            check(inShadow.compareDocumentPosition(child) & 1, "shadow tree root");
            const detachedAttr = document.createAttribute("z");
            check(detachedAttr.compareDocumentPosition(detachedAttr) === 0 &&
              (detachedAttr.compareDocumentPosition(parent) & 33) === 33 &&
              (parent.compareDocumentPosition(detachedAttr) & 33) === 33, "detached attribute");
            const invalid = {};
            check(rejects("TypeError", () => Node.prototype.compareDocumentPosition.call(invalid, invalid)) &&
              rejects("TypeError", () => parent.compareDocumentPosition()) &&
              rejects("TypeError", () => parent.compareDocumentPosition(null)) &&
              rejects("TypeError", () => parent.compareDocumentPosition(1)) &&
              rejects("TypeError", () => Node.prototype.compareDocumentPosition.call({}, parent)), "conversion");
            """
        )
    }

    @Test func xpathEvaluateSupportsAxesPredicatesAndResultTypes() async throws {
        try await check(
            """
            <div id=wrap>
              <link rel="preload" as="fetch" href="/a">
              <link rel="canonical" href="/b">
              <ul class="items">
                <li data-kind="alpha">First</li>
                <li data-kind="beta">Second</li>
                <li data-kind="beta-two">Third</li>
              </ul>
            </div>
            """,
            """
            check(XPathResult.ANY_TYPE === 0 && XPathResult.NUMBER_TYPE === 1 &&
              XPathResult.STRING_TYPE === 2 && XPathResult.BOOLEAN_TYPE === 3 &&
              XPathResult.UNORDERED_NODE_ITERATOR_TYPE === 4 && XPathResult.ORDERED_NODE_ITERATOR_TYPE === 5 &&
              XPathResult.UNORDERED_NODE_SNAPSHOT_TYPE === 6 && XPathResult.ORDERED_NODE_SNAPSHOT_TYPE === 7 &&
              XPathResult.ANY_UNORDERED_NODE_TYPE === 8 && XPathResult.FIRST_ORDERED_NODE_TYPE === 9,
              "constants");
            const first = document.evaluate(
              "//link[@as='fetch' and @rel='preload']",
              root, null, XPathResult.FIRST_ORDERED_NODE_TYPE, null
            );
            check(first instanceof XPathResult && first.resultType === 9 &&
              first.singleNodeValue && first.singleNodeValue.getAttribute("href") === "/a", "first ordered");
            const none = document.evaluate(
              "//link[@as='missing']", root, null, XPathResult.FIRST_ORDERED_NODE_TYPE, null
            );
            check(none.singleNodeValue === null, "empty single");
            const snap = document.evaluate(
              ".//LI[contains(@data-kind, 'beta')]", root, null, XPathResult.ORDERED_NODE_SNAPSHOT_TYPE, null
            );
            check(snap.snapshotLength === 2 &&
              snap.snapshotItem(0).textContent === "Second" &&
              snap.snapshotItem(1).textContent === "Third" &&
              snap.snapshotItem(2) === null, "snapshot and HTML casing");
            const iter = document.evaluate(
              ".//ul/li[position() > 1]", root, null, XPathResult.ORDERED_NODE_ITERATOR_TYPE, null
            );
            const texts = [];
            for (let n = iter.iterateNext(); n; n = iter.iterateNext()) texts.push(n.textContent);
            check(texts.join(",") === "Second,Third", "iterator and position");
            const count = document.evaluate("count(.//li)", root, null, XPathResult.NUMBER_TYPE, null);
            const str = document.evaluate("string(.//li[last()])", root, null, XPathResult.STRING_TYPE, null);
            const bool = document.evaluate("boolean(.//li[@data-kind='alpha'])", root, null, XPathResult.BOOLEAN_TYPE, null);
            const anyNum = document.evaluate("1 + 2 * 3", root, null, XPathResult.ANY_TYPE, null);
            check(count.numberValue === 3 && str.stringValue === "Third" &&
              bool.booleanValue === true && anyNum.resultType === 1 && anyNum.numberValue === 7,
              "scalars and ANY_TYPE");
            check(rejects("SyntaxError", () => document.evaluate("//div[", root, null, 0, null)) &&
              rejects("TypeError", () => first.numberValue) &&
              rejects("TypeError", () => document.evaluate("//div", {}, null, 0, null)),
              "error handling");
            """
        )
    }

    @Test func xpathEvaluatorAndExpressionInterfacesSupportCompilationAndBrandChecks() async throws {
        try await check(
            "<section><p data-k='1'>One</p><p data-k='2'>Two</p></section>",
            """
            const evaluator = new XPathEvaluator();
            check(evaluator instanceof XPathEvaluator && XPathEvaluator.length === 0, "evaluator ctor");
            check(rejects("TypeError", () => new XPathExpression()), "expression non-constructible");

            const expr = evaluator.createExpression(".//p[@data-k='2']");
            const docExpr = document.createExpression("count(.//p)");
            check(expr instanceof XPathExpression && docExpr instanceof XPathExpression, "expression instances");
            check(evaluator.createNSResolver(root) === root && document.createNSResolver(root) === root, "ns resolver");

            const single = expr.evaluate(root, XPathResult.FIRST_ORDERED_NODE_TYPE, null);
            const direct = evaluator.evaluate("string(.//p[@data-k='1'])", root, null, XPathResult.STRING_TYPE, null);
            const count = docExpr.evaluate(root, XPathResult.NUMBER_TYPE, null);
            check(single instanceof XPathResult && single.singleNodeValue.textContent === "Two", "compiled eval");
            check(direct.stringValue === "One" && count.numberValue === 2, "evaluator and doc expression");

            check(rejects("TypeError", () => XPathExpression.prototype.evaluate.call({}, root)) &&
              rejects("TypeError", () => XPathEvaluator.prototype.createExpression.call({}, "/")) &&
              rejects("TypeError", () => XPathEvaluator.prototype.evaluate.call({}, "/", root)) &&
              rejects("SyntaxError", () => evaluator.createExpression("//p[")),
              "brand and syntax checks");
            """
        )
    }

    @Test func xpathCoreFunctionsAndFollowingPrecedingAxes() async throws {
        try await check(
            """
            <article id="top">
              <div id="a"><span id="a1">10</span></div>
              <div id="b"><span id="target">20</span><em id="b2">bad</em></div>
              <div id="c"><p id="c1">30</p></div>
              <svg id="graphic" width="1" height="1"></svg>
            </article>
            """,
            """
            const evalStr = (expr, ctx = root) =>
              document.evaluate(expr, ctx, null, XPathResult.STRING_TYPE, null).stringValue;
            const evalNum = (expr, ctx = root) =>
              document.evaluate(expr, ctx, null, XPathResult.NUMBER_TYPE, null).numberValue;
            const evalIDs = (expr, ctx = root) => {
              const snap = document.evaluate(expr, ctx, null, XPathResult.ORDERED_NODE_SNAPSHOT_TYPE, null);
              const out = [];
              for (let i = 0; i < snap.snapshotLength; i++) {
                if (snap.snapshotItem(i).id) out.push(snap.snapshotItem(i).id);
              }
              return out.join(",");
            };

            const target = document.getElementById("target");
            // following & preceding exclude descendants/ancestors; ordered results are in document order while predicates use axis order.
            check(evalIDs("following::*", target) === "b2,c,c1,graphic", "following axis");
            check(evalIDs("preceding::*", target) === "a,a1", "preceding axis document order");
            check(evalIDs("preceding::*[1]", target) === "a1", "preceding positional predicate");
            check(evalIDs("following::*[1]", target) === "b2", "following positional predicate");

            // String functions.
            check(evalStr("concat('a', '-', 2, '-', true())") === "a-2-true", "concat");
            check(evalStr("substring('abcdef', 2, 3)") === "bcd", "substring normal");
            check(evalStr("substring('abcdef', 4)") === "def", "substring no length");
            check(evalStr("substring('abcdef', 1.5, 2.6)") === "bcd", "substring rounding");
            check(evalStr("substring('abcdef', 0, 3)") === "ab", "substring zero start");
            check(evalStr("substring('abcdef', 0 div 0, 2)") === "", "substring NaN start");
            check(evalStr("substring('abcdef', -1 div 0, 1 div 0)") === "", "substring -Inf + Inf");
            check(evalStr("substring-before('a:b:c', ':')") === "a", "substring-before");
            check(evalStr("substring-before('abc', ':')") === "", "substring-before miss");
            check(evalStr("substring-before('abc', '')") === "", "substring-before empty needle");
            check(evalStr("substring-after('a:b:c', ':')") === "b:c", "substring-after");
            check(evalStr("substring-after('abc', ':')") === "", "substring-after miss");
            check(evalStr("substring-after('abc', '')") === "abc", "substring-after empty needle");
            check(evalStr("translate('barabc', 'ab', 'XZ')") === "ZXrXZc", "translate basic");
            check(evalStr("translate('hello', 'el', 'E')") === "hEo", "translate deletion");
            check(evalStr("translate('aaa', 'aa', 'XY')") === "XXX", "translate first wins");

            // Math functions including NaN, negative zero, and half-to-+Infinity rounding.
            check(evalNum("sum(.//span | .//p)") === 60, "sum numeric nodes");
            check(Number.isNaN(evalNum("sum(.//em)")), "sum NaN node");
            check(evalNum("sum(.//nonexistent)") === 0, "sum empty nodeset");
            check(evalNum("floor(3.9)") === 3 && evalNum("floor(-3.1)") === -4, "floor");
            check(evalNum("ceiling(3.1)") === 4 && evalNum("ceiling(-3.9)") === -3, "ceiling");
            check(Object.is(evalNum("ceiling(-0.5)"), -0), "ceiling -0.5 preserves -0");
            check(evalNum("round(1.5)") === 2 && evalNum("round(-1.5)") === -1 && evalNum("round(2.5)") === 3, "round half to +Inf");
            check(Object.is(evalNum("round(-0.5)"), -0) && Number.isNaN(evalNum("round(0 div 0)")), "round -0.5 and NaN");

            // id() and namespace-uri().
            check(evalIDs("id('c1 a1 missing')") === "a1,c1", "id() document order");
            check(evalIDs("id('missing')") === "", "id() empty");
            check(evalStr("namespace-uri(id('a'))") === "http://www.w3.org/1999/xhtml", "namespace-uri html");
            check(evalStr("namespace-uri(id('graphic'))") === "http://www.w3.org/2000/svg", "namespace-uri svg");
            check(evalStr("namespace-uri(.//nonexistent)") === "", "namespace-uri empty nodeset");
            check(evalStr("namespace-uri()", document.getElementById("graphic")) === "http://www.w3.org/2000/svg", "namespace-uri context");
            """
        )
    }
}
