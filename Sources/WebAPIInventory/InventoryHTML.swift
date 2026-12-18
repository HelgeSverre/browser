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
            #filters {display:grid; grid-template-columns:2fr 1fr 3fr 2fr 2.5fr auto; gap:.8rem; align-items:end; margin:1.5rem 0 .9rem}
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
            [role=region] {overflow:auto; max-height:62vh; border:1px solid var(--line); border-radius:.45rem}
            table {width:100%; min-width:48rem; border-spacing:0; text-align:left; table-layout:fixed}
            th,td {padding:.55rem .85rem; vertical-align:top; border-bottom:1px solid var(--line)}
            thead {position:sticky; top:0; background:var(--wash)}
            #results thead th:first-child {width:36%}
            #results thead th:nth-child(4) {width:18%}
            #results tbody th {font:600 .92em/1.55 ui-monospace,Menlo,monospace}
            #summary label {display:inline-flex; align-items:center; gap:.6rem; margin-bottom:.7rem}
            #summary select {width:auto}
            #summary table {min-width:72rem; table-layout:auto; font-variant-numeric:tabular-nums}
            #summary tbody button {border:0; background:none; padding:0; text-align:left; color:var(--link); text-decoration:underline}
            #summary th:first-child {position:sticky; left:0; width:22%; background:Canvas}
            #summary thead {z-index:1}
            #summary thead th:first-child {background:var(--wash)}
            td details a {display:block; margin:.25rem 0}
            main>details {margin:1.5rem 0; border-top:1px solid var(--line); padding-top:.8rem}
            main>details>summary {font-size:1.15rem; font-weight:600}
            article {border-left:3px solid var(--line); padding-left:1rem; margin:1.5rem 0}
            article p {margin:.35rem 0}
            footer {font-size:.9em; margin-top:2rem}
            @media (max-width:62rem) {
              #filters {grid-template-columns:1fr 1fr}
              input,select {font-size:1rem}
              #statuses button {flex:1 0 25%}
              #summary table {table-layout:fixed; min-width:86rem}
              #summary th:first-child {box-sizing:border-box; width:min(42vw,16rem)}
              #results table {min-width:54rem}
              #summary tbody button {max-width:100%; overflow-wrap:anywhere}
            }
            </style>
            <header>
              <h1>Web API inventory</h1>
              <nav><a href="#evidence">Behavioral evidence</a><a href="#unresolved">Unresolved cases</a></nav>
            </header>
            <main>
            <p>Rows compare named Web IDL properties with JavaScript exposure. They omit binding boilerplate and
            do not verify algorithms, overloads or descriptor flags. Web Platform Tests (WPT) links show related
            sources without claiming any tests passed.</p>
            <noscript>Enable JavaScript to filter this offline report.</noscript>
            <div id="filters">
              <label>Global<select id="scope"></select></label>
              <label>Origin<select id="origin"><option value="https">HTTPS</option><option value="http">HTTP</option></select></label>
              <label>API family<select id="family"><option value="">All API families</option></select></label>
              <label>Specification<select id="spec"><option value="">All specifications</option></select></label>
              <label>Interface or member<input type="search" id="query" placeholder="Search properties"></label>
              <button id="reset">Reset</button>
            </div>
            <div role="group" aria-label="Filter by observation" id="statuses"></div>
            <details id="summary">
              <summary>Property counts by API family and specification</summary>
              <p>Counts use only the selected global and origin. Select a row name to explore its properties.</p>
              <label>Group by<select id="group"><option value="family">API family</option>
                <option value="spec">Specification</option></select></label>
              <div tabindex="0" role="region" aria-label="Property counts">
                <table aria-label="Property counts by observation">
                  <thead><tr id="headings"></tr></thead><tbody id="totals"></tbody>
                </table>
              </div>
            </details>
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
            <p>Partial flags misplaced properties or uncertain placement. Wrong kind indicates a type mismatch.
            Unexpected flags exposure outside the declared conditions. Unverified means the probe lacked enough evidence.
            Unprobed globals have no runtime measurements.</p>
            <details id="mismatches" hidden><summary>Prototype mismatches</summary><ul></ul></details>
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
                    link(details, path, '\#(WPTIndex.repository)/' + kind + '/' + data.wpt + '/' + file);
                  }
                }
                if (wpt.missingPaths.length) add(details, 'small', 'Missing paths • ' + wpt.missingPaths.join(', '));
              }, {once:true});
            }
            const familyOf = new Map();
            for (const [name, specs] of Object.entries(data.families)) {
              for (const spec of specs) familyOf.set(spec, name);
            }
            const named = new Set(data.rows.map(row => row.idl.spec));
            const groups = {scope:Object.keys(data.globals), family:Object.keys(data.families), spec:Object.keys(data.specs)};
            for (const [id, keys] of Object.entries(groups)) {
              for (const key of keys.sort()) $(id).add(new Option(key, key));
            }
            $('summary').querySelector('summary').append(' (' + groups.family.length +
              ' families, ' + groups.spec.length + ' specifications)');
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
            function count(counts, result) {
              counts.all++;
              counts[result] = (counts[result] || 0) + 1;
            }
            function summarize() {
              if (!$('summary').open) return;
              const group = $('group').value, bySpec = group === 'spec';
              const totals = new Map(groups[group].map(name => [name, {all:0}]));
              const scope = $('scope').value, origin = $('origin').value;
              for (const row of data.rows) {
                if (row.idl.exposure !== scope) continue;
                const spec = row.idl.spec;
                count(totals.get(bySpec ? spec : familyOf.get(spec)), row[origin]);
              }
              $('headings').replaceChildren();
              const headings = [bySpec ? 'Specification' : 'API family', ...Object.values(labels)];
              if (bySpec) headings.push('WPT sources');
              for (const title of headings) add($('headings'), 'th', title).scope = 'col';
              $('totals').replaceChildren();
              for (const [name, counts] of totals) {
                const row = add($('totals'), 'tr');
                const heading = add(row, 'th');
                heading.scope = 'row';
                add(heading, 'button', name).onclick = () => {
                  $('family').value = bySpec ? familyOf.get(name) : name;
                  $('spec').value = bySpec ? name : '';
                  $('query').value = '';
                  active = 'all';
                  $('summary').open = false;
                  filter();
                  $(group).focus();
                };
                if (bySpec) add(heading, 'small', named.has(name) ? familyOf.get(name) : 'No named properties');
                for (const key of Object.keys(labels)) add(row, 'td', number(counts[key] || 0));
                if (bySpec) sources(add(row, 'td'), name);
              }
            }
            function filter(offset = 0) {
              start = offset;
              const scope = $('scope').value, origin = $('origin').value, spec = $('spec').value;
              const family = $('family').value, query = $('query').value.trim().toLowerCase();
              const counts = {all:0}, matches = [];
              for (const row of data.rows) {
                const idl = row.idl, result = row[origin];
                if (idl.exposure !== scope || (spec && idl.spec !== spec)) continue;
                if (family && familyOf.get(idl.spec) !== family) continue;
                if (query && !property(idl).toLowerCase().includes(query)) continue;
                count(counts, result);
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
              if (spec && !named.has(spec)) $('count').textContent = 'This specification has no named properties in the inventory.';
              if (family && spec && familyOf.get(spec) !== family) $('count').textContent = 'This specification belongs to another API family.';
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
              $('family').value = $('spec').value = $('query').value = '';
              active = 'all';
              filter();
              summarize();
            }
            $('previous').onclick = () => filter(start - size);
            $('next').onclick = () => filter(start + size);
            $('reset').onclick = reset;
            $('summary').ontoggle = summarize;
            $('group').oninput = summarize;
            $('filters').oninput = event => {
              filter();
              if (['scope', 'origin'].includes(event.target.id)) summarize();
            };
            reset();

            for (const item of data.evidence) {
              const article = add($('evidence'), 'article');
              add(article, 'b', item.feature);
              article.append(' · ');
              link(article, item.spec, item.href);
              add(article, 'p', item.behavior);
              if (item.gap !== '-') add(article, 'p', 'Gap • ' + item.gap);
              for (const path of [item.source, item.test]) {
                if (path !== '-') link(add(article, 'small'), path, data.repository + '/blob/' + data.revision + '/' + path);
              }
            }
            for (const probe of data.probes) {
              const scope = probe.scope + (probe.secure ? ' HTTPS' : ' HTTP');
              for (const [name, problem] of Object.entries(probe.sampleMismatches)) {
                add($('mismatches').querySelector('ul'), 'li', scope + ' · ' + name + ' · ' + problem);
              }
              for (const [name, chain] of Object.entries(probe.inheritanceMismatches)) {
                add($('mismatches').querySelector('ul'), 'li', scope + ' · ' + name +
                  ' expected ' + data.parents[name] + ', observed chain ' + (chain.join(' → ') || 'empty'));
              }
            }
            $('mismatches').hidden = !$('mismatches').querySelector('li');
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
