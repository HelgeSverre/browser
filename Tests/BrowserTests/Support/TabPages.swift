import Foundation
import Networking
import Synchronization
import Testing

/// Serves the test pages from memory: each path is a page, a few answer slowly, fail or set cookies,
/// and a page without a title of its own is titled with the cookies it was sent.
final class TabPages: URLProtocol, @unchecked Sendable {
    static func session(serving protocols: [AnyClass] = [TabPages.self]) -> BrowserSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = protocols
        return BrowserSession(configuration: configuration)
    }

    private struct Pending: Sendable {
        let request: TabPages
    }
    private static let held = Mutex<Pending?>(nil)
    static var readPending: Bool { held.withLock { $0 != nil } }
    static func finishRead() {
        let loading = held.withLock { value in
            defer { value = nil }
            return value
        }
        loading?.request.respond(body: "received")
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/favicon.ico", url.host == "icons.test" {
            respond(data: NetworkPages.pixel, status: 200, contentType: "image/png")
            return
        }
        if url.path == "/bytes-data" {
            respond(data: Data([0, 1, 127, 255]), status: 201, contentType: "application/octet-stream")
            return
        }
        if url.path == "/clip.mp4" {
            respond(data: Data([0, 0, 0, 24, 102, 116, 121, 112]), status: 200, contentType: "video/mp4")
            return
        }
        if url.path == "/slow" {
            Self.held.withLock { $0 = Pending(request: self) }
            return
        }
        if url.path == "/unreachable" {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let cookie = request.value(forHTTPHeaderField: "Cookie") ?? "missing"
        let referrer = request.value(forHTTPHeaderField: "Referer") ?? ""
        let body: String =
            switch url.path {
            case "/pending-module":
                """
                <title>Pending</title>
                <style>p { background: teal }</style>
                <p>Opening</p>
                <script type="module" src="/slow"></script>
                """
            case "/fixed-text":
                "<b style='position:fixed;top:20px;right:32px'>word</b>"
            case "/media-menu":
                """
                <style>
                body { margin:0; position:relative }
                video { display:block; position:absolute; top:0 }
                #clip { left:0; width:200px; height:120px }
                #own { left:210px; width:100px; height:60px }
                </style>
                <video id=clip src="clip.mp4" preload=none></video>
                <video id=own src="clip.mp4" preload=none loop></video>
                <script>
                const clip = document.getElementById("clip");
                const show = () => {
                  document.title = [clip.loop, clip.controls, clip.playbackRate].join(" ");
                };
                new MutationObserver(show).observe(clip, { attributes: true });
                clip.addEventListener("ratechange", show);
                document.getElementById("own").addEventListener("contextmenu", event => {
                  event.preventDefault();
                });
                </script>
                """
            case "/fullscreen-video":
                """
                <style>
                body { margin:0; position:relative }
                video { display:block; position:absolute }
                #small { left:4px; top:5px; width:64px; height:32px }
                #large { left:20px; top:35px; width:160px; height:90px }
                #controls { position:absolute; left:20px; top:95px; width:160px; height:30px }
                </style>
                <video id=small></video>
                <video id=large></video>
                <div id=controls>controls</div>
                """
            case "/ticking":
                """
                <title>Ticking</title>
                <script>
                  function tick(count) {
                    document.title = "tick " + count;
                    if (count < 40) setTimeout(() => tick(count + 1), 1);
                  }
                  setTimeout(() => tick(1), 1);
                </script>
                """
            case "/escape":
                """
                <title>Escape</title><a href="about:settings">Settings</a>
                <script>setTimeout(() => { location.href = "about:settings"; }, 0)</script>
                """
            case "/marked":
                """
                <title>Marked</title>
                <link rel=icon href="data:image/gif;base64,R0lGODlhAgABAIAAAAAAAP///ywAAAAAAgABAAACAkwKADs=">
                """
            case "/delayed-mark":
                "<title>Ready</title><link rel=icon href=/slow>"
            case "/start":
                "<title>First</title><a href='/next'>Next</a><div style='height:2400px'></div>"
            case "/hover":
                """
                <title>Hover</title>
                <style>body { margin:0 } a, div { display:block; height:40px } .rest { height:4000px }</style>
                <a href="guide/layout?view=single#top">Guide</a><div></div>
                <a class=rest href="mailto:hello@example.test">Write</a>
                <script>
                  document.addEventListener("mousedown", event => {
                    document.title = "down " + Math.round(event.clientX) + " " + Math.round(event.clientY);
                  });
                </script>
                """
            case "/frame":
                """
                <style>body{margin:0} iframe{display:block;width:120px;height:60px;border:0}</style>
                <a href="/behind"><iframe src="https://child.test/docs/start"></iframe></a>
                """
            case "/leaving":
                """
                <script>
                  sessionStorage.log = "";
                  onhashchange = () => { sessionStorage.log += "hash "; };
                  let swap;
                  onpageswap = e => { swap = e; sessionStorage.log += "swap "; };
                  addEventListener("pageswap", e => {
                    const a = e.activation;
                    if (e === swap && e instanceof PageSwapEvent && e.isTrusted && e.target === window &&
                        !e.bubbles && !e.cancelable && e.viewTransition === null &&
                        a instanceof NavigationActivation && a.navigationType === "push" &&
                        a.from === navigation.currentEntry && a.from.url === location.href &&
                        a.entry.url === location.origin + "/arriving" && !a.entry.sameDocument &&
                        a.entry.index === -1) sessionStorage.log += "verified ";
                  });
                  onpagehide = () => { sessionStorage.log += "hide "; };
                </script>
                """
            case "/arriving":
                """
                <script>
                  let log = "", reveal;
                  onload = () => { sessionStorage.log += "load "; };
                  onpageshow = () => { sessionStorage.log += "show "; };
                  onpagereveal = e => { reveal = e; log += "reveal "; };
                  addEventListener("pagereveal", e => {
                    if (e === reveal && e instanceof PageRevealEvent && e.isTrusted && e.target === window &&
                        !e.bubbles && !e.cancelable && e.viewTransition === null) log += "verified ";
                  });
                  requestAnimationFrame(() => {
                    log += "frame ";
                    requestAnimationFrame(() => { document.title = sessionStorage.log + log + "end"; });
                  });
                </script>
                """
            case "/draft":
                """
                <title>Draft</title><p>Text</p>
                <script>
                  onbeforeunload = () => {
                    localStorage.asked = Number(localStorage.asked ?? 0) + 1;
                    return false;
                  };
                  onpagehide = event => {
                    const entry = event instanceof PageTransitionEvent && !event.persisted ? "hide" : "bad";
                    localStorage.hidden = localStorage.hidden ? localStorage.hidden + "," + entry : entry;
                  };
                </script>
                """
            case "/docs/start":
                """
                <base href="guides/">
                <style>body{margin:0} a{display:block;height:20px}</style>
                <a href="next" target="_blank"><span>Next</span></a>
                <a href="javascript:void(0)">Action</a>
                """
            case "/framed":
                """
                <title>Framed</title>
                <style>body{margin:0} iframe{display:block;width:120px;height:60px;border:0}</style>
                <iframe src="/framed-links"></iframe>
                """
            case "/framed-file":
                """
                <style>body{margin:0} iframe{display:block;width:120px;height:60px;border:0}</style>
                <iframe src="/file-link"></iframe>
                """
            case "/file-link":
                "<style>body{margin:0} a{display:block;height:20px}</style><a href='/bytes-data'>File</a>"
            case "/strict":
                """
                <style>body{margin:0} iframe{display:block;width:120px;height:60px;border:0}</style>
                <iframe src="https://other.test/strict-link"></iframe>
                """
            case "/strict-link":
                """
                <style>body{margin:0} a{display:block;height:20px}</style>
                <a href="https://example.test/cookies" target="_top">Cookies</a>
                """
            case "/framed-links":
                """
                <style>body{margin:0} a{display:block;height:20px}</style>
                <a href="/next">Frame</a><a href="/two" target="_top">Tab</a>
                """
            case "/two":
                "<script>document.title = 'reload:' + history.state + ':' + history.length</script>"
            case "/return":
                "<script>if (history.state === null) history.back()</script>"
            case "/steps":
                """
                <script>
                  onpopstate = e => { document.title = e.state + ':' + history.length; };
                  history.pushState(1, '', '/one');
                  setTimeout(() => {
                    history.pushState(2, '', '/two');
                    document.title = history.state + ':' + history.length;
                  }, 0);
                </script>
                """
            case "/redirect":
                """
                <script>setTimeout(() => {
                  document.cookie = 'answer=kept; Path=/';
                  location.replace('/next');
                }, 0)</script>
                """
            case "/rollover":
                """
                <style>
                  body { margin:0; height:1800px } a { display:block; width:120px; height:40px }
                  @media (hover:hover) { a:hover { width:90px; cursor:crosshair } }
                  a:focus-visible { width:150px } a:active { width:110px }
                </style>
                <a href="/one">One</a><a href="/two">Two</a>
                """
            case "/tab":
                """
                <style>body { margin:0 } div { height:1700px } a { display:block; height:30px }</style>
                <a href="/before">Before</a><div></div><span tabindex="-1">Middle</span><a href="/after">After</a>
                <script>
                  document.querySelector("span").focus({preventScroll: true});
                  document.addEventListener("mousedown", e => e.preventDefault());
                  document.addEventListener("click", e => e.preventDefault());
                  document.addEventListener("keydown", e => {
                    if (e.shiftKey && e.key === "Tab" && e.target === document.activeElement) {
                      e.preventDefault();
                      document.title = "canceled";
                    }
                  }, {once: true});
                </script>
                """
            case "/actions":
                """
                <title>Ready</title>
                <style>
                  body { margin:0 } a { display:block; height:20px }
                  section:hover a { height:32px }
                  section:active a { height:44px }
                </style>
                <section><a href="/first"><span>Pointer</span></a></section><a href="/second">Keyboard</a>
                <script>
                  const section = document.querySelector("section");
                  const link = section.querySelector("a");
                  const next = document.querySelector("section + a");
                  section.addEventListener("mouseenter", e => {
                    if (section.matches(":hover")) document.title = "enter";
                  });
                  section.addEventListener("mouseleave", e => { document.title = "leave"; });
                  section.addEventListener("focusin", e => {
                    if (document.activeElement === link && section.matches(":focus-within")
                        && !link.matches(":focus-visible")) document.title = "pointer";
                  });
                  link.addEventListener("click", e => {
                    e.preventDefault();
                    if (e.target === document.querySelector("span") && !link.matches(":active")) document.title = "click";
                  });
                  next.addEventListener("focus", e => {
                    if (e.relatedTarget === link && next.matches(":focus-visible")) document.title = "keyboard";
                  });
                  next.addEventListener("blur", e => { if (document.activeElement === document.body) document.title = "blur"; });
                </script>
                """
            case "/links":
                """
                <title>Ready</title><style>body { margin:0 } .tall { height:80px }</style>
                <div id=gap></div><a href="/next">First</a> <a id=other href="/next">Second</a>
                <script>
                  let ready = true;
                  const pending = location.search ? setTimeout(() => { ready = false; }, 2000) : 0;
                  const other = document.querySelector("#other");
                  other.addEventListener("click", event => {
                    event.preventDefault();
                    clearTimeout(pending);
                    if (ready && event.metaKey && event.button === 0 && event.target === other) {
                      setTimeout(() => {
                        document.title = "clicked";
                        document.getElementById("gap").className = "tall";
                      }, 0);
                    }
                  });
                  document.addEventListener("click", event => {
                    if (event.detail === 0) document.cookie = "origin=key; Path=/";
                  });
                </script>
                """
            case "/owner":
                """
                <script>
                  const worker = new Worker('/work.js', {type: location.search.slice(1)});
                  let last = 0, batch = 0;
                  worker.onmessage = event => {
                    if (!(event.data > last)) return;
                    last = event.data;
                    document.title = 'batch ' + (++batch);
                    document.cookie = 'batch=' + batch;
                    setTimeout(() => {
                      document.title = 'timer';
                      worker.postMessage(null);
                    }, 0);
                  };
                </script>
                """
            case "/work.js":
                """
                fetch('/slow');
                let total = 0, report = true;
                self.onmessage = () => { report = true; };
                setInterval(() => {
                  for (let i = 1; i <= 500; i++) total += i;
                  if (report) postMessage(total);
                  report = false;
                }, 0);
                """
            case "/pending":
                """
                <a href="/next">Next</a>
                <script>
                  document.addEventListener("click", event => {
                    event.preventDefault();
                    document.title = "clicked";
                  });
                  setTimeout(() => { document.title = "timer"; }, 0);
                  fetch("/slow").then(r => r.text()).then(value => { document.title += ":" + value; });
                </script>
                """
            case "/fetch":
                """
                <style>body { margin:0 } .updated { height:52px }</style>
                <div id="gap"></div><a href="/next">Next</a>
                <script>
                  document.cookie = 'sent=1; Path=/';
                  let result = '';
                  fetch('/answer#hidden').then(response => {
                    if (response.ok || response.url !== location.origin + '/answer' ||
                        response.headers.get('set-cookie') !== null || response.headers.get('X-Detail') !== 'shown')
                      throw new Error();
                    result = response.status + ':';
                    return response.text().then(value => {
                      result += value + ':';
                      if (response.bodyUsed) return response.json();
                    });
                  }).catch(error => {
                    result += error.name + ':';
                    return fetch('/invalid').then(response => response.json());
                  }).catch(error => {
                    result += error.name + ':';
                    return window.fetch('data', {credentials:'omit'}).then(response => response.json());
                  }).then(data => {
                    document.getElementById('gap').className = data.style;
                    document.title = result + document.cookie.split('; ')[1];
                  });
                </script>
                """
            case "/bytes":
                """
                <script>
                  fetch('/bytes-data').then(response => {
                    if (!(response instanceof Response) || response.status !== 201 ||
                        response.headers.get('content-type') !== 'application/octet-stream' || response.bodyUsed)
                      throw new Error();
                    return response.arrayBuffer().then(buffer => {
                      if (!(buffer instanceof ArrayBuffer) || buffer.byteLength !== 4 || !response.bodyUsed)
                        throw new Error();
                      return response.text();
                    });
                  }).then(() => { document.title = 'read'; }, error => { document.title = 'bytes:' + error.name; });
                </script>
                """
            case "/answer": cookie
            case "/launch":
                """
                <button>Open</button>
                <script>
                  document.title = open() === null ? 'blocked' : 'unexpected';
                  document.cookie = 'id=shared; Path=/';
                  sessionStorage.setItem('key', 'first');
                  onmessage = e => {
                    if (e.source === child) document.title = e.data + '/' + sessionStorage.getItem('key');
                  };
                  document.querySelector('button').onclick = () => {
                    window.child = open('/slow');
                    if (child && open() === null) document.title = 'opened';
                  };
                </script>
                """
            case "/receiver":
                """
                <script>
                  const value = sessionStorage.getItem('key');
                  if (opener) {
                    document.title = ['\(cookie)', value, history.length, '\(referrer)'].join(" ");
                    sessionStorage.setItem('key', 'second');
                    onmessage = e => { if (e.data === 'finish') close(); };
                    opener.postMessage('received', '*');
                  } else {
                    document.title = 'independent/' + value;
                  }
                </script>
                """
            case "/invalid": "{"
            case "/data":
                #"""
                {"style":"updated"}
                """#
            case "/rejected":
                """
                <script>
                  const url = location.search === '?cors' || location.search === '?mode'
                    ? 'https://elsewhere.test/private' : '/private';
                  const options = location.search === '?method' ? {method:'TRACE'}
                    : location.search === '?mode' ? {mode:'same-origin'} : {};
                  fetch(url, options).then(response => { document.title = 'read'; },
                    error => { document.title = error.name; });
                </script>
                """
            case "/private":
                "unshared"
            case "/visibility":
                """
                <script>
                  document.title = document.visibilityState;
                  document.onvisibilitychange = () => document.title += '/' + document.visibilityState;
                </script>
                """
            case "/control":
                """
                <title>Control</title><button>Action</button>
                <script>
                  const button = document.querySelector("button");
                  button.addEventListener("blur", () => { document.title = "blurred"; });
                  button.addEventListener("click", () => {
                    document.title = document.activeElement === button ? "pressed" : "lost";
                  });
                </script>
                """
            case "/text-field":
                "<title>Field</title><input type=text value='alpha beta'>"
            case "/viewport":
                """
                <style>body { margin:0 }</style><body>
                <script>
                  const initial = document.body.getBoundingClientRect();
                  window.onload = () => {
                    const loaded = document.body.getClientRects()[0];
                    document.title = [Math.floor(initial.width), Math.floor(loaded.height),
                      screen.width, screen.availHeight, devicePixelRatio, outerWidth, outerHeight, screenX, screenY].join();
                    screen.onchange = () => document.title = "screen changed";
                  };
                </script>
                <style>body { height:100vh }</style>
                """
            case "/frame-keys":
                """
                <title>Parent</title>
                <iframe src="/key-target"></iframe>
                <button>Outside</button>
                <script>
                  function record(event) { if (event.key === "Enter") document.title += event.type; }
                  document.addEventListener("keydown", record);
                  document.addEventListener("keyup", record);
                </script>
                """
            case "/frame-only":
                "<iframe src='/key-target'></iframe><div style='height:4000px'></div>"
            case "/key-target":
                """
                <a href="#">Child</a><script>
                  const link = document.querySelector("a");
                  function record(event) {
                    if (event.key === "Tab") return;
                    link.setAttribute("href", link.getAttribute("href") + event.type);
                    if (event.type === "click" || event.key === "PageDown") event.preventDefault();
                  }
                  link.addEventListener("keydown", record);
                  link.addEventListener("keyup", record);
                  link.addEventListener("click", record);
                </script>
                """
            case "/embed":
                """
                <style>body{margin:0} iframe{display:block;width:100%;height:60px;border:0}</style>
                <iframe src="/responsive"></iframe>
                <script>if (location.search) setTimeout(() => {}, 60000)</script>
                """
            case "/responsive":
                """
                <style>body{margin:0} a{display:block;height:20px}</style><a href="/next">Link</a>
                <script>
                  function update() { document.querySelector('a').style.width = innerWidth / 2 + 'px'; }
                  update();
                  onresize = () => requestAnimationFrame(update);
                </script>
                """
            case "/tree":
                """
                <script>
                  function size(node) {
                    let total = 1;
                    for (const child of node.children) total += size(child);
                    return total;
                  }
                  let root = { children: [] };
                  for (let i = 1; i < 240; ++i) root = { children: [root] };
                  for (let i = 0; i < 4; ++i) setTimeout(() => document.title = i + ':' + size(root), 0);
                </script>
                """
            case "/timer":
                """
                <title>Initial</title>
                <style>body { margin:0 } .tall { height:140px } a { display:block; height:20px }</style>
                <div id="block"></div><a href="/next">Next</a>
                <script>
                  setTimeout(() => {
                    document.getElementById("block").className = "tall";
                    document.title = "Updated";
                  }, 0);
                </script>
                """
            case "/console":
                """
                <title>Console</title>
                <script>
                  console.log("ready");
                  setTimeout(() => { console.warn("slow"); }, 0);
                  setTimeout(() => { throw new TypeError("broken"); }, 0);
                  const basket = { count: 2, get total() { document.title = "read"; return 5; } };
                </script>
                """
            case "/addresses":
                """
                <title>Addresses</title>
                <style>.photo { background-image: url("back.png"), linear-gradient(red, blue) }</style>
                <nav><a href="/start">Home</a> <a href="next#part">Next</a></nav>
                <main>
                <a href="mailto:a@example.test?subject=Hi">Ann</a>
                <a href="mailto:b%2Bx@example.test,c@example.test">Team</a>
                <a href="tel:+47%20123;ext=9">Call</a> <a href="/start"><img src="logo.png" alt="Logo"></a>
                <a href="javascript:void 0">Menu</a> <a>No address</a>
                <div class="photo"></div><video src="clip.mp4" poster="poster.png" title="Clip"></video>
                </main>
                """
            case "/console-next":
                "<title>Next</title><script>console.info('next');</script>"
            default:
                "<title>\(cookie)</title>"
            }
        respond(body: body)
    }

    private func respond(body: String) {
        respond(
            data: Data(body.utf8),
            status: request.url?.path == "/answer" ? 404 : 200,
            contentType: request.url?.pathExtension == "js" ? "text/javascript" : "text/html"
        )
    }

    private func respond(data: Data, status: Int, contentType: String) {
        guard let url = request.url, let client else { return }
        var headers = ["Content-Type": contentType]
        if url.path == "/start" { headers["Set-Cookie"] = "session=shared; Path=/" }
        if url.path == "/strict" { headers["Set-Cookie"] = "strict=1; Path=/; SameSite=Strict" }
        switch url.path {
        case "/answer":
            headers["Set-Cookie"] = "received=1; Path=/"
            headers["X-Detail"] = "shown"
        case "/data":
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        case "/rejected" where url.query == "connect":
            headers["Content-Security-Policy"] = "script-src 'unsafe-inline'; connect-src 'none'"
        case "/rejected" where url.query == "fallback":
            headers["Content-Security-Policy"] = "script-src 'unsafe-inline'; default-src 'none'"
        case "/private":
            #expect(
                url.host == "elsewhere.test"
                    && request.value(forHTTPHeaderField: "Origin") == "https://example.test"
            )
        default: break
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: nil,
            headerFields: headers
        )!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: data)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        if request.url?.path == "/slow" {
            Self.held.withLock { if $0?.request === self { $0 = nil } }
        }
    }
}
