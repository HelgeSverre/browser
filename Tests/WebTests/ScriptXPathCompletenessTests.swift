import Foundation
import Networking
import Testing

@testable import Web

@Suite("XPath 1.0 / DOM XPath completeness")
struct ScriptXPathCompletenessTests {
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
                  function snapshotList(doc, expr, ctx, resolver = null) {
                    const snap = doc.evaluate(expr, ctx, resolver, XPathResult.ORDERED_NODE_SNAPSHOT_TYPE, null);
                    const out = [];
                    for (let i = 0; i < snap.snapshotLength; i++) out.push(snap.snapshotItem(i));
                    return out;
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

    @Test(
        "XPathNSResolver resolves function, object, and Node resolvers and throws NamespaceError on missing prefixes"
    )
    func namespaceResolvers() async throws {
        try await check(
            "",
            """
            const xml = new DOMParser().parseFromString(
              '<root xmlns:a="urn:alpha" xmlns:b="urn:beta" xmlns:x="urn:attr">' +
              '  <a:item x:code="1" plain="p">first</a:item>' +
              '  <a:extra x:code="2">second</a:extra>' +
              '  <b:item x:flag="yes">third</b:item>' +
              '  <local>fourth</local>' +
              '</root>',
              'application/xml'
            );

            // 1. Function resolver: prefix:local, prefix:*, @prefix:local, @prefix:*
            const fnResolver = (p) => ({ p1: 'urn:alpha', p2: 'urn:beta', attr: 'urn:attr' }[p] || null);
            const alphaItems = snapshotList(xml, '//p1:item', xml, fnResolver);
            check(alphaItems.length === 1 && alphaItems[0].textContent === 'first', 'prefix:local match');

            const allAlpha = snapshotList(xml, '//p1:*', xml, fnResolver);
            check(allAlpha.map(n => n.localName).join(',') === 'item,extra', 'prefix:* match');

            const codeAttrs = snapshotList(xml, '//@attr:code', xml, fnResolver);
            check(codeAttrs.length === 2 && codeAttrs.map(a => a.value).join(',') === '1,2', '@prefix:local match');

            const allNsAttrs = snapshotList(xml, '//@attr:*', xml, fnResolver);
            check(allNsAttrs.map(a => a.localName + '=' + a.value).join(',') === 'code=1,code=2,flag=yes', '@prefix:* match');

            // 2. Object resolver with lookupNamespaceURI method + createExpression
            const objResolver = {
              lookupNamespaceURI(prefix) { return prefix === 'bns' ? 'urn:beta' : null; }
            };
            const compiled = xml.createExpression('//bns:item', objResolver);
            const betaSingle = compiled.evaluate(xml, XPathResult.FIRST_ORDERED_NODE_TYPE, null);
            check(betaSingle.singleNodeValue && betaSingle.singleNodeValue.textContent === 'third', 'object resolver createExpression');

            // 3. Node resolver from createNSResolver
            const nodeResolver = xml.createNSResolver(xml.documentElement);
            const fromNode = snapshotList(xml, '//a:item | //b:item', xml, nodeResolver);
            check(fromNode.map(n => n.textContent).join(',') === 'first,third', 'Node resolver');

            // Unprefixed name in XML matches only null-namespace elements
            const localOnly = snapshotList(xml, '//local', xml, null);
            check(localOnly.length === 1 && localOnly[0].textContent === 'fourth', 'unprefixed null-ns XML');
            check(snapshotList(xml, '//item', xml, null).length === 0, 'unprefixed XML does not match namespaced');

            // Unresolvable prefix throws NamespaceError in both evaluate and createExpression
            check(rejects('NamespaceError', () => xml.evaluate('//missing:item', xml, fnResolver, 0, null)), 'evaluate missing prefix');
            check(rejects('NamespaceError', () => xml.evaluate('//a:item', xml, null, 0, null)), 'evaluate null resolver');
            check(rejects('NamespaceError', () => xml.createExpression('//missing:*', objResolver)), 'createExpression missing prefix');
            check(rejects('TypeError', () => xml.createExpression('//local', 42)), 'invalid resolver type');
            """
        )
    }

    @Test("processing-instruction() node tests match all PIs or specific targets")
    func processingInstructionNodeTests() async throws {
        try await check(
            "",
            """
            const xml = new DOMParser().parseFromString(
              '<doc><?alpha one?><item><?beta two?></item><?alpha three?><!--note--></doc>',
              'application/xml'
            );

            const allPIs = snapshotList(xml, '//processing-instruction()', xml);
            check(allPIs.length === 3, 'all PIs count: ' + allPIs.length);
            check(allPIs.map(p => p.target + ':' + p.data).join('|') === 'alpha:one|beta:two|alpha:three', 'all PIs content');

            const alphaPIs = snapshotList(xml, '//processing-instruction("alpha")', xml);
            check(alphaPIs.length === 2 && alphaPIs.map(p => p.data).join(',') === 'one,three', 'targeted PI');

            const betaSingle = xml.evaluate(
              '//processing-instruction(\\'beta\\')',
              xml, null, XPathResult.FIRST_ORDERED_NODE_TYPE, null
            ).singleNodeValue;
            check(betaSingle && betaSingle.target === 'beta' && betaSingle.data === 'two', 'single targeted PI');

            const piNameOverall = xml.evaluate('local-name((//processing-instruction())[2])', xml, null, XPathResult.STRING_TYPE, null).stringValue;
            check(piNameOverall === 'beta', 'local-name of 2nd overall PI');
            const piNamePerParent = xml.evaluate('local-name(//processing-instruction()[2])', xml, null, XPathResult.STRING_TYPE, null).stringValue;
            check(piNamePerParent === 'alpha', 'local-name of 2nd child PI of doc');

            check(rejects('SyntaxError', () => xml.createExpression('//processing-instruction(123)')), 'invalid PI test');
            """
        )
    }

    @Test("lang() checks nearest ancestor xml:lang and HTML lang with case-insensitive subtag matching")
    func langFunction() async throws {
        try await check(
            """
            <div id="outer" lang="en-US">
              <p id="p1">English US</p>
              <div id="mid" lang="fr-CA">
                <span id="s1">French CA</span>
                <em id="e1" lang="">Cleared</em>
              </div>
            </div>
            <div id="nolang"><b id="b1">None</b></div>
            """,
            """
            const evalBool = (doc, expr, ctx) =>
              doc.evaluate(expr, ctx, null, XPathResult.BOOLEAN_TYPE, null).booleanValue;

            check(evalBool(document, "lang('en')", document.getElementById('p1')), 'subtag match en');
            check(evalBool(document, "lang('EN-us')", document.getElementById('p1')), 'case-insensitive exact match');
            check(!evalBool(document, "lang('en-GB')", document.getElementById('p1')), 'different region');
            check(!evalBool(document, "lang('e')", document.getElementById('p1')), 'prefix must break at hyphen');
            check(evalBool(document, "lang('fr')", document.getElementById('s1')), 'nearest ancestor overrides outer');
            check(!evalBool(document, "lang('en')", document.getElementById('s1')), 'outer language shadowed');
            check(!evalBool(document, "lang('fr')", document.getElementById('e1')), 'empty lang stops inheritance');
            check(!evalBool(document, "lang('en')", document.getElementById('b1')), 'no lang returns false');

            // XML xml:lang inheritance
            const xml = new DOMParser().parseFromString(
              '<doc xml:lang="de-AT"><child><leaf/></child><other xml:lang="ja"/></doc>',
              'application/xml'
            );
            const leaf = xml.getElementsByTagName('leaf')[0];
            const other = xml.getElementsByTagName('other')[0];
            check(evalBool(xml, "lang('de')", leaf) && evalBool(xml, "lang('DE-at')", leaf), 'xml:lang ancestor');
            check(!evalBool(xml, "lang('ja')", leaf) && evalBool(xml, "lang('ja')", other), 'xml:lang isolation');
            """
        )
    }

    @Test("filter expressions evaluate predicates in document order and support trailing location steps")
    func filterExpressions() async throws {
        try await check(
            """
            <div id="box">
              <ul id="u1"><li id="a">A</li><li id="b">B</li></ul>
              <ul id="u2"><li id="c">C</li><li id="d">D</li></ul>
            </div>
            """,
            """
            // Compare //li[2] (2nd li per ul) vs (.//li)[2] (2nd li overall in document order)
            const perParent = snapshotList(document, './/li[2]', root).map(n => n.id);
            check(perParent.join(',') === 'b,d', 'step predicate per parent');

            const globalSecond = snapshotList(document, '(.//li)[2]', root).map(n => n.id);
            check(globalSecond.join(',') === 'b', 'filter expr overall 2nd');

            const globalThird = snapshotList(document, '(.//li)[3]', root).map(n => n.id);
            check(globalThird.join(',') === 'c', 'filter expr overall 3rd');

            // Filter expression with trailing steps
            const secondUlFirstLi = snapshotList(document, '(.//ul)[2]/li[1]', root).map(n => n.id);
            check(secondUlFirstLi.join(',') === 'c', 'filter expr trailing steps');

            // Function call filter expression with predicate and trailing step
            const fromId = snapshotList(document, "id('u2 u1')[1]/li[last()]", root).map(n => n.id);
            check(fromId.join(',') === 'b', 'fn filter expr with predicate and step');

            // Union inside filter expression sorts in document order
            const unionFiltered = snapshotList(document, "(.//li[@id='d'] | .//li[@id='a'])[1]", root).map(n => n.id);
            check(unionFiltered.join(',') === 'a', 'union document order in filter');

            // Filtering non-node-set throws TypeError
            check(rejects('TypeError', () => document.evaluate("string('hi')[1]", root, null, 0, null)), 'non-nodeset filter');
            """
        )
    }

    @Test("reverse axes evaluate predicates in proximity order while ordered results sort in document order")
    func reverseAxisOrdering() async throws {
        try await check(
            """
            <div id="d0">
              <div id="d1">
                <span id="s1">1</span>
                <span id="s2">2</span>
                <span id="s3">3</span>
              </div>
            </div>
            """,
            """
            const s3 = document.getElementById('s3');

            // ancestor::*[1] is immediate parent (proximity order), ancestor::* is document order
            const nearestAnc = snapshotList(document, 'ancestor::*[1]', s3).map(n => n.id);
            check(nearestAnc.join(',') === 'd1', 'ancestor[1] proximity');
            const allAnc = snapshotList(document, 'ancestor::div', s3).map(n => n.id);
            check(allAnc.join(',') === 'd0,d1', 'ancestor result document order');

            // preceding-sibling::*[1] is s2 (closest), preceding-sibling::* is s1,s2 (document order)
            const prev1 = snapshotList(document, 'preceding-sibling::*[1]', s3).map(n => n.id);
            check(prev1.join(',') === 's2', 'preceding-sibling[1] proximity');
            const prev2 = snapshotList(document, 'preceding-sibling::*[2]', s3).map(n => n.id);
            check(prev2.join(',') === 's1', 'preceding-sibling[2] proximity');
            const prevAll = snapshotList(document, 'preceding-sibling::*', s3).map(n => n.id);
            check(prevAll.join(',') === 's1,s2', 'preceding-sibling result document order');

            // Filter expression over reverse axis evaluates in document order: (preceding-sibling::*)[1] is s1
            const prevFilterFirst = snapshotList(document, '(preceding-sibling::*)[1]', s3).map(n => n.id);
            check(prevFilterFirst.join(',') === 's1', 'filter over reverse axis uses document order');
            """
        )
    }

    @Test("XPathResult.invalidIteratorState reflects DOM mutations and iterateNext throws InvalidStateError")
    func iteratorInvalidationOnMutation() async throws {
        try await check(
            "<ul id='list'><li id='i1'>1</li><li id='i2'>2</li></ul>",
            """
            const iter = document.evaluate('.//li', root, null, XPathResult.ORDERED_NODE_ITERATOR_TYPE, null);
            const snap = document.evaluate('.//li', root, null, XPathResult.ORDERED_NODE_SNAPSHOT_TYPE, null);
            const num = document.evaluate('count(.//li)', root, null, XPathResult.NUMBER_TYPE, null);

            check(iter.invalidIteratorState === false, 'valid before mutation');
            check(iter.iterateNext().id === 'i1', 'first iterateNext succeeds');
            check(iter.invalidIteratorState === false, 'still valid mid-iteration');

            // Mutate the document
            const extra = document.createElement('li');
            extra.textContent = '3';
            document.getElementById('list').appendChild(extra);

            check(iter.invalidIteratorState === true, 'iterator invalidated after DOM mutation');
            check(rejects('InvalidStateError', () => iter.iterateNext()), 'iterateNext throws InvalidStateError');

            // Non-iterator results remain unaffected
            check(snap.invalidIteratorState === false && snap.snapshotLength === 2, 'snapshot unaffected');
            check(num.invalidIteratorState === false && num.numberValue === 2, 'number result unaffected');

            // Attribute mutation also invalidates an iterator
            const iter2 = document.evaluate('.//li', root, null, XPathResult.UNORDERED_NODE_ITERATOR_TYPE, null);
            check(iter2.invalidIteratorState === false, 'iter2 valid initially');
            document.getElementById('i1').setAttribute('data-changed', '1');
            check(iter2.invalidIteratorState === true, 'iter2 invalidated after attribute mutation');
            check(rejects('InvalidStateError', () => iter2.iterateNext()), 'iter2 throws InvalidStateError');
            """
        )
    }
}
