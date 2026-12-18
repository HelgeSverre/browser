import Foundation

enum InventoryHTML {
    static func render(json: Data) -> String {
        // An HTML parser recognizes a closing script tag even in a JSON string.
        let report = String(decoding: json, as: UTF8.self).replacingOccurrences(of: "<", with: #"\u003c"#)
        return #"""
            <!doctype html>
            <html lang="en">
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <title>Web API inventory</title>
            <style>
            :root {color-scheme:light dark; --line:#ccd4dd; --wash:#f2f5f8; --dim:#4f6171; --link:#1158a5;
                   --good:#007051; --warn:#965400; --bad:#b02834}
            @media (prefers-color-scheme:dark) {
              :root {--line:#454d59; --wash:#252d35; --dim:#b8c3d0; --link:#88c7ff;
                     --good:#64deb2; --warn:#ffd078; --bad:#ff949f}
            }
            body {max-width:85rem; margin:2rem auto; padding:0 3%; font:15px/1.5 system-ui,sans-serif; overflow-wrap:anywhere}
            header,nav,#pages,#statuses {display:flex; flex-wrap:wrap; gap:.55rem; align-items:center}
            header {justify-content:space-between}
            h1 {margin:0; font-size:2rem; letter-spacing:-.035em}
            nav {gap:1rem}
            a,summary {color:var(--link); text-underline-offset:.18em}
            summary,button:enabled {cursor:pointer}
            small,p,footer {color:var(--dim)}
            small {display:block; font-size:.88em; font-weight:400}
            #filters {display:grid; grid-template-columns:2fr 1fr 2fr 3fr auto; gap:.8rem; align-items:end; margin:1.5rem 0 .9rem}
            label,thead {font-size:.9rem; font-weight:600}
            label {min-width:0}
            input,select,button {box-sizing:border-box; background:Canvas; color:CanvasText; border:1px solid var(--line);
                                padding:.45rem .65rem; border-radius:.4rem; font:inherit}
            input,select {display:block; margin-top:.3rem; width:100%; height:2.35rem; font-weight:400}
            button:disabled {opacity:.5}
            button:enabled:hover,tbody tr:hover {background:var(--wash)}
            button[aria-pressed=true] {border-color:var(--link); box-shadow:inset 0 0 0 1px var(--link); font-weight:600}
            :focus-visible {outline:3px solid var(--link); outline-offset:2px}
            #statuses button {flex:auto; text-align:left; font-size:.9em}
            strong {display:block; font-size:1.3rem; font-variant-numeric:tabular-nums}
            .observed {color:var(--good)}
            .wrongKind,.missing,.unexpected {color:var(--bad)}
            .partial,.gated {color:var(--warn)}
            .unprobed,.unverified {color:var(--dim)}
            #pages {margin:1.1rem 0 .6rem}
            #count {margin-right:auto; font-variant-numeric:tabular-nums}
            #results {overflow:auto; max-height:62vh; border:1px solid var(--line); border-radius:.45rem}
            table {width:100%; min-width:48rem; border-spacing:0; text-align:left; table-layout:fixed}
            th,td {padding:.55rem .85rem; vertical-align:top; border-bottom:1px solid var(--line)}
            thead {position:sticky; top:0; background:var(--wash)}
            thead th:first-child {width:36%}
            thead th:nth-child(4) {width:18%}
            tbody th {font:600 .92em/1.55 ui-monospace,Menlo,monospace}
            td details a {display:block; margin:.25rem 0}
            main>details {margin:1.5rem 0; border-top:1px solid var(--line); padding-top:.8rem}
            main>details>summary {font-size:1.15rem; font-weight:600}
            article {border-left:3px solid var(--line); padding-left:1rem; margin:1.5rem 0}
            article p {margin:.35rem 0}
            footer {font-size:.9em; margin-top:2rem}
            @media (max-width:50rem) {
              #filters {grid-template-columns:1fr 1fr}
              input,select {font-size:1rem}
              #statuses button {flex:1 0 25%}
            }
            </style>
            <header>
              <h1>Web API inventory</h1>
              <nav><a href="#evidence">Behavioral evidence</a><a href="#unresolved">Unresolved cases</a></nav>
            </header>
            <main>
            <p>Rows compare JavaScript properties with Web IDL. Exposure alone cannot establish correct behavior.
            Web Platform Tests (WPT) links identify related tests by specification.</p>
            <noscript>Enable JavaScript to filter this offline report.</noscript>
            <div id="filters">
              <label>Global<select id="scope"></select></label>
              <label>Origin<select id="origin"><option value="https">HTTPS</option><option value="http">HTTP</option></select></label>
              <label>Specification<select id="spec"><option value="">All specifications</option></select></label>
              <label>Interface or member<input type="search" id="query" placeholder="Search properties"></label>
              <button id="reset">Reset</button>
            </div>
            <div role="group" aria-label="Filter by observation" id="statuses"></div>
            <div id="pages">
              <span role="status" id="count"></span>
              <button id="previous">Previous</button><button id="next">Next</button>
            </div>
            <div id="results" tabindex="0" role="region" aria-label="Property observations">
              <table aria-label="Property observations">
                <thead><tr><th scope="col">Property</th><th scope="col">Observation</th><th scope="col">IDL placement</th>
                <th scope="col">Specification</th><th scope="col">WPT sources</th></tr></thead>
                <tbody id="rows"></tbody>
              </table>
            </div>
            <p>Partial means the property appeared elsewhere or its placement could not be confirmed.
            Unexpected indicates exposure outside the declared scope. Unverified means the probe lacked enough evidence.
            Unprobed globals have no runtime measurements.</p>
            <details id="evidence"><summary>Behavioral evidence</summary></details>
            <details id="unresolved"><summary>Unresolved cases</summary><ul></ul></details>
            </main>
            <footer></footer>
            <script type="application/json" id="report">\#(report)</script>
            <script>
            const $ = id => document.getElementById(id);
            const data = JSON.parse($('report').textContent);
            const labels = {all:'All', observed:'Observed', missing:'Missing', partial:'Partial', wrongKind:'Wrong kind',
                            unexpected:'Unexpected', gated:'Gated', unverified:'Unverified', unprobed:'Unprobed'};
            const number = n => n.toLocaleString('en');
            function add(parent, tag, text = '') {
              const node = document.createElement(tag);
              node.textContent = text;
              parent.append(node);
              return node;
            }
            function link(parent, text, href) {
              let url;
              try { url = new URL(href); } catch {}
              if (!url || !['https:', 'http:'].includes(url.protocol)) return add(parent, 'span', text);
              const anchor = add(parent, 'a', text);
              anchor.href = url.href;
              anchor.rel = 'noreferrer';
              anchor.target = '_blank';
            }
            function sources(cell, spec) {
              const wpt = data.specs[spec];
              if (!wpt) return cell.textContent = 'No index';
              const groups = [
                ['IDL', wpt.interfacePath ? [wpt.interfacePath] : []],
                ['Direct harnesses', wpt.directHarnessPaths], ['Directories', wpt.paths],
                ['Harnesses in directories', wpt.harnessPaths], ['Selected tests', wpt.selected]
              ];
              if (!groups.some(([,paths]) => paths.length) && !wpt.missingPaths.length) return cell.textContent = 'None linked';
              const details = add(cell, 'details');
              add(details, 'summary', 'View sources');
              details.addEventListener('toggle', () => {
                for (const [title, paths] of groups) {
                  if (paths.length) add(details, 'b', title);
                  for (const path of paths) {
                    const file = path.replace(/^\//, '').replace(/\.any(\.worker)?\.html$/, '.any.js');
                    const kind = paths === wpt.paths ? 'tree' : 'blob';
                    link(details, path, 'https://github.com/web-platform-tests/wpt/' + kind + '/' + data.wpt + '/' + file);
                  }
                }
                if (wpt.missingPaths.length) add(details, 'small', 'Missing paths • ' + wpt.missingPaths.join(', '));
              }, {once:true});
            }
            for (const key of Object.keys(data.globals).sort()) $('scope').add(new Option(key, key));
            for (const key of [...new Set(data.rows.map(row => row.idl.spec))].sort()) $('spec').add(new Option(key, key));
            const size = 50;
            const property = idl => idl.placement === 'object' ? idl.interface : idl.interface + '.' + idl.property;
            let start, active;
            const buttons = new Map();
            for (const [key, name] of Object.entries(labels)) {
              const button = add($('statuses'), 'button', name);
              add(button, 'strong').className = key;
              button.onclick = () => { active = key; filter(); };
              buttons.set(key, button);
            }
            function filter(offset = 0) {
              start = offset;
              const scope = $('scope').value, origin = $('origin').value, spec = $('spec').value;
              const query = $('query').value.trim().toLowerCase();
              const counts = {all:0}, matches = [];
              for (const row of data.rows) {
                const idl = row.idl, result = row[origin];
                if (idl.exposure !== scope || (spec && idl.spec !== spec)) continue;
                if (query && !property(idl).toLowerCase().includes(query)) continue;
                counts.all++;
                counts[result] = (counts[result] || 0) + 1;
                if (active === 'all' || active === result) matches.push(row);
              }
              for (const [key, button] of buttons) {
                button.setAttribute('aria-pressed', key === active);
                button.lastChild.textContent = number(counts[key] || 0);
              }
              const end = Math.min(start + size, matches.length);
              $('previous').disabled = !start;
              $('next').disabled = end === matches.length;
              $('count').textContent = matches.length
                ? number(start + 1) + '–' + number(end) + ' of ' + number(matches.length)
                : 'No matching properties. Clear a filter or choose another global.';
              if (counts.unprobed === counts.all) $('count').append(' · No runtime measurements');
              $('rows').replaceChildren();
              $('results').scrollTop = 0;
              for (const item of matches.slice(start, end)) {
                const idl = item.idl;
                const row = add($('rows'), 'tr');
                add(row, 'th', property(idl)).scope = 'row';
                const result = item[origin];
                add(row, 'td', labels[result]).className = result;
                const placement = add(row, 'td', idl.placement);
                add(placement, 'small', [idl.kind, ...idl.gates].join(' · '));
                link(add(row, 'td'), idl.spec, idl.href);
                sources(add(row, 'td'), idl.spec);
              }
            }
            function reset() {
              $('scope').value = 'Window';
              $('origin').value = 'https';
              $('spec').value = $('query').value = '';
              active = 'all';
              filter();
            }
            $('previous').onclick = () => filter(start - size);
            $('next').onclick = () => filter(start + size);
            $('reset').onclick = reset;
            $('filters').oninput = () => filter();
            reset();

            for (const item of data.evidence) {
              const article = add($('evidence'), 'article');
              add(article, 'b', item.feature);
              article.append(' · ');
              link(article, item.spec, item.href);
              add(article, 'p', item.behavior);
              if (item.gap !== '-') add(article, 'p', 'Gap • ' + item.gap);
              for (const path of [item.source, item.test]) {
                if (path !== '-') link(add(article, 'small'), path, 'https://github.com/HelgeSverre/browser/blob/' + data.revision + '/' + path);
              }
            }
            for (const item of data.unresolved) add($('unresolved').querySelector('ul'), 'li', item);
            for (const key of ['evidence', 'unresolved']) {
              $(key).querySelector('summary').append(' (' + number(data[key].length) + ')');
              document.querySelector('a[href="#' + key + '"]').onclick = () => { $(key).open = true; };
            }
            document.querySelector('footer').textContent = ['Browser ' + data.revision.slice(0,12),
              'Webref ' + data.webref.slice(0,12), 'WPT ' + data.wpt.slice(0,12)].join('  ·  ');
            </script>
            </html>
            """#
    }
}
