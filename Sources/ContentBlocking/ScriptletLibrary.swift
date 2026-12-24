/// Scriptlets in the page's own language. They run before the page's scripts, and keep the original
/// built-ins, because a page can replace those and a scriptlet can wrap one that this file needs.
///
/// The behaviour follows the public documentation of the filter syntax. The code is this browser's own.
enum ScriptletLibrary {
    /// A function expression that takes `[[name, ...arguments], ...]`.
    static let source = #"""
        (calls => {
        'use strict'
        const {apply, construct, defineProperty, getOwnPropertyDescriptor, getPrototypeOf, ownKeys} = Reflect
        const uncurry = method => (self, ...rest) => apply(method, self, rest)
        const includes = uncurry(String.prototype.includes)
        const startsWith = uncurry(String.prototype.startsWith)
        const indexOf = uncurry(String.prototype.indexOf)
        const slice = uncurry(String.prototype.slice)
        const split = uncurry(String.prototype.split)
        const replaceAll = uncurry(String.prototype.replaceAll)
        const replace = uncurry(String.prototype.replace)
        const exec = uncurry(RegExp.prototype.exec)
        const functionText = uncurry(Function.prototype.toString)
        const listen = uncurry(EventTarget.prototype.addEventListener)
        const queryAll = uncurry(Document.prototype.querySelectorAll)
        const elementMatches = uncurry(Element.prototype.matches)
        const closest = uncurry(Element.prototype.closest)
        const getAttribute = uncurry(Element.prototype.getAttribute)
        const setAttribute = uncurry(Element.prototype.setAttribute)
        const removeAttribute = uncurry(Element.prototype.removeAttribute)
        const parseJSON = JSON.parse
        const writeJSON = JSON.stringify
        const later = setTimeout.bind(window)
        const clock = Date.now
        const random = Math.random
                const cookies = getOwnPropertyDescriptor(Document.prototype, 'cookie')
        const isObject = value => value !== null && (typeof value === 'object' || typeof value === 'function')
        const noop = () => {}

        // Errors that stop a page's script. The page's own error handlers must not see them.
        const token = 'x' + slice(random().toString(36), 2)
        const abort = () => { throw new ReferenceError(token) }
        listen(window, 'error', event => {
            if (!includes(String(event.message), token)) return
            event.stopImmediatePropagation()
            event.preventDefault()
        }, true)

        // MARK: Arguments

        const expression = (text, flags = '') => {
            const parts = exec(/^\/(.+)\/([a-z]*)$/s, text)
            return parts && new RegExp(parts[1], parts[2] || flags)
        }

        // A test for plain text or `/expression/`. `!` in front inverts it, and an empty one is always true.
        const pattern = (text = '') => {
            const isInverted = text.length > 1 && text[0] === '!'
            if (isInverted) text = slice(text, 1)
            if (text === '') return () => true
            const regular = expression(text)
            return value => {
                if (regular) regular.lastIndex = 0
                return (regular ? exec(regular, value) !== null : includes(String(value), text)) !== isInverted
            }
        }

        // `key, value` pairs after the positional arguments.
        const pairs = list => {
            const found = {}
            for (let index = 0; index + 1 < list.length; index += 2) found[list[index]] = list[index + 1]
            return found
        }

        const textOf = value => {
            try {
                if (typeof value === 'function') return functionText(value)
                if (isObject(value) && typeof value.handleEvent === 'function') return functionText(value.handleEvent)
                return String(value)
            } catch { return '' }
        }

        const constants = {
            'undefined': undefined, 'false': false, 'true': true, 'null': null, '': '', '\'\'': '', 'emptyStr': '',
            'yes': 'yes', 'no': 'no', 'on': 'on', 'off': 'off', 'NaN': NaN,
        }
        const freshConstants = {
            '[]': () => [], 'emptyArr': () => [], '{}': () => ({}), 'emptyObj': () => ({}),
            'noopFunc': () => function() {}, 'trueFunc': () => function() { return true },
            'falseFunc': () => function() { return false }, 'throwFunc': () => function() { throw '' },
            'noopCallbackFunc': () => function() { return function() {} },
            'noopPromiseResolve': () => function() { return Promise.resolve(new Response()) },
            'noopPromiseReject': () => function() { return Promise.reject() },
        }
        const own = (object, key) => getOwnPropertyDescriptor(object, key) !== undefined

        // Returns `[value]`, or undefined when a list without trust may not use the value.
        const constant = (text, isTrusted) => {
            if (own(constants, text)) return [constants[text]]
            if (own(freshConstants, text)) return [freshConstants[text]()]
            if (exec(/^-?\d+(\.\d+)?$/, text) && (isTrusted || Math.abs(text) <= 0x7fff)) return [Number(text)]
            if (!isTrusted) return undefined
            if (startsWith(text, 'json:')) return [parseJSON(slice(text, 5))]
            if (text[0] === '{') try { return [parseJSON(text).value] } catch {}
            return [text]
        }

        const body = (directive = '', isTrusted) => {
            const size = exec(/^length:(\d+)(?:-(\d+))?$/, directive)
            if (directive === 'true' || size) {
                const least = size ? Number(size[1]) : 10
                const most = size?.[2] ? Number(size[2]) : least
                let text = ''
                // Half a million characters is the most that the filter syntax allows.
                const count = Math.min(least + Math.floor(random() * (most - least + 1)), 500000)
                while (text.length < count) text += slice(random().toString(36), 2)
                return slice(text, 0, count)
            }
            if (directive === 'emptyObj') return '{}'
            if (directive === 'emptyArr') return '[]'
            return isTrusted && directive !== 'emptyStr' ? directive : ''
        }

        // MARK: Properties

        const descriptor = (owner, name) => {
            for (let object = owner; isObject(object); object = getPrototypeOf(object)) {
                const found = getOwnPropertyDescriptor(object, name)
                if (found) return found
            }
        }

        // Calls `install` with the object that holds the last name of a path. A missing or replaced parent
        // gets an accessor, so that `install` also runs for an object that the page assigns later.
        const reach = (owner, path, install) => {
            const dot = indexOf(path, '.')
            if (dot < 0) return install(owner, path)
            const name = slice(path, 0, dot)
            const rest = slice(path, dot + 1)
            const existing = owner[name]
            if (isObject(existing)) reach(existing, rest, install)
            const known = getOwnPropertyDescriptor(owner, name)
            if (known ? !known.configurable || (known.get && !known.set) : name in owner) return
            let value = existing
            defineProperty(owner, name, {
                configurable: true,
                enumerable: known?.enumerable ?? true,
                get() { return known?.get ? apply(known.get, this, []) : value },
                set(next) {
                    if (known?.set) apply(known.set, this, [next])
                    else value = next
                    if (isObject(next)) reach(next, rest, install)
                },
            })
        }

        const trap = (path, {read = noop, write = noop}) => reach(window, path, (owner, name) => {
            const known = descriptor(owner, name)
            if (getOwnPropertyDescriptor(owner, name)?.configurable === false) return
            let value = known && !known.get ? known.value : undefined
            defineProperty(owner, name, {
                configurable: true,
                enumerable: known?.enumerable ?? true,
                get() {
                    read()
                    return known?.get ? apply(known.get, this, []) : value
                },
                set(next) {
                    write()
                    if (known?.set) apply(known.set, this, [next])
                    else value = next
                },
            })
        })

        const find = (root, path) => {
            const names = split(path, '.')
            const name = names.pop()
            let owner = root
            for (const part of names) {
                owner = owner?.[part]
                if (!isObject(owner)) return undefined
            }
            return [owner, name]
        }

        // Replaces a function with one that asks `handler`. A Proxy still looks like a built-in.
        const wrap = (path, handler) => {
            const [owner, name] = find(window, path) ?? []
            const original = owner?.[name]
            if (typeof original !== 'function') return
            const known = descriptor(owner, name)
            if (known.get || (!known.writable && !known.configurable)) return
            const proxy = new Proxy(original, {
                apply: (target, self, args) => handler(args, () => apply(target, self, args), self),
                construct: (target, args, derived) => handler(args, () => construct(target, args, derived)),
            })
            if (own(owner, name) && !known.configurable) owner[name] = proxy
            else defineProperty(owner, name, {...known, value: proxy})
        }

        const stack = () => {
            const page = split(location.href, '#')[0]
            const lines = split(String(new Error().stack), '\n')
            return lines.filter(line => !includes(line, 'browser:scriptlets'))
                .map(line => replaceAll(line, page, 'inlineScript')).join('\t')
        }

        // MARK: Documents

        const elements = selector => {
            try { return [...queryAll(document, selector)] } catch { return [] }
        }

        // Runs now, because the parser has already built the document, and again when it changes.
        const onChange = (action, isLasting = true) => {
            action()
            listen(document, 'DOMContentLoaded', () => action(), {once: true})
            listen(window, 'load', () => action(), {once: true})
            if (!isLasting) return
            let isWaiting = false
            new MutationObserver(() => {
                if (isWaiting) return
                isWaiting = true
                later(() => { isWaiting = false; action() }, 20)
            }).observe(document, {childList: true, subtree: true, attributes: true, attributeFilter: ['href', 'class']})
        }

        const rewriteText = (name, test, rewrite) => {
            const isName = expression(name) ? pattern(name) : value => value === name.toLowerCase()
            const visit = node => {
                if (isName(node.nodeName.toLowerCase())) {
                    const text = node.textContent
                    if (test(text)) {
                        const next = rewrite(text)
                        if (next !== text) node.textContent = next
                    }
                }
                for (let child = node.firstChild; child; child = child.nextSibling) visit(child)
            }
            visit(document)
            new MutationObserver(records => {
                for (const record of records) for (const node of record.addedNodes) visit(node)
            }).observe(document, {childList: true, subtree: true})
        }

        const replacing = (text, replacement) => {
            const regular = expression(text, 'gms')
            if (regular) return value => replace(value, regular, replacement)
            return value => text === '' ? value : replaceAll(value, text, () => replacement)
        }

        const writeCookie = text => apply(cookies.set, document, [text])
        const readCookies = () => split(apply(cookies.get, document, []), ';').map(item => {
            const equals = indexOf(item, '=')
            return [slice(item, 0, equals < 0 ? undefined : equals).trim(), equals < 0 ? '' : slice(item, equals + 1).trim()]
        })

        const harmless = exec.bind(null, /^(|true|false|yes|no|y|n|on|off|ok|accept|accepted|reject|rejected|allow|allowed|deny|denied|disallow|enable|enabled|disable|disabled|necessary|required|essential|nonessential|approved|dismiss|dismissed|hide|hidden|undefined|null|\{\}|\[\]|"")$/i)
        const isHarmless = value => harmless(value) !== null || (exec(/^\d+$/, value) !== null && Number(value) <= 0x7fff)

        const dynamic = value => {
            value = replaceAll(value, '$now$', String(clock()))
            value = replaceAll(value, '$currentDate$', String(new Date()))
            return replaceAll(value, '$currentISODate$', new Date().toISOString())
        }

        const setCookie = (name, value, expires, path, options, isTrusted) => {
            if (!isTrusted && !isHarmless(value)) return
            if (isTrusted) value = dynamic(value)
            const before = readCookies().find(item => item[0] === name)?.[1]
            if (before === value && expires === '') return
            let text = `${name}=${value}`
            if (expires !== '') {
                const seconds = {'1day': 86400, '1year': 31536000}[expires] ?? Number(expires)
                text += `; expires=${new Date(seconds === 0 ? 0 : clock() + seconds * 1000).toUTCString()}`
            }
            if (path !== 'none') text += `; path=${path || '/'}`
            if (options.domain) text += `; domain=${options.domain}`
            if (location.protocol === 'https:') text += '; secure'
            writeCookie(text)
            if (options.reload && before !== value && readCookies().some(item => item[0] === name && item[1] === value)) {
                location.reload()
            }
        }

        const setStorage = (kind, key, value, isTrusted) => {
            const storage = window[kind]
            if (value === '$remove$') {
                const regular = expression(key)
                const keys = []
                for (let index = 0; index < storage.length; index += 1) keys.push(storage.key(index))
                for (const name of keys) if (regular ? exec(regular, name) : name === key) storage.removeItem(name)
                return
            }
            value = {emptyObj: '{}', emptyArr: '[]', emptyStr: ''}[value] ?? value
            if (isTrusted) value = dynamic(value)
            else if (!isHarmless(value)) return
            storage.setItem(key, value)
        }

        // MARK: Requests

        const requestKeys = ['url', 'method', 'body', 'mode', 'credentials', 'cache', 'redirect', 'referrer', 'integrity']

        // `method:POST url:/ads/`, or one pattern for the address. No pattern matches nothing.
        const requestTest = (text = '') => {
            if (text === '') return () => false
            const tests = split(text, /\s+/).map(part => {
                const colon = indexOf(part, ':')
                const key = slice(part, 0, colon)
                return requestKeys.includes(key) ? [key, pattern(slice(part, colon + 1))] : ['url', part === '*' ? () => true : pattern(part)]
            })
            return request => tests.every(([key, test]) => test(String(request[key] ?? '')))
        }

        const fetchDetails = ([input, options]) => {
            const details = {}
            const isRequest = isObject(input) && 'url' in input
            for (const key of requestKeys) details[key] = options?.[key] ?? (isRequest && key !== 'body' ? input[key] : undefined)
            details.url = String(isRequest ? input.url : input)
            try { details.url = new URL(details.url, document.baseURI).href } catch {}
            details.method = String(details.method ?? 'GET').toUpperCase()
            return details
        }

        const response = (text, source) => {
            const headers = new Headers(source.headers)
            if (!source.headers) headers.set('content-type', 'text/plain')
            const made = new Response(text, {status: source.status ?? 200, statusText: source.statusText ?? 'OK', headers})
            defineProperty(made, 'url', {value: source.url})
            if (source.type) defineProperty(made, 'type', {value: source.type})
            return made
        }

        const preventFetch = (props, directive, type, options, isTrusted) => {
            const test = requestTest(props)
            wrap('fetch', (args, proceed) => {
                const details = fetchDetails(args)
                if (!test(details)) return proceed()
                const made = () => response(body(directive, isTrusted), {url: details.url, type})
                const wait = Number(options.throttle) || 0
                return wait > 0 ? new Promise(resolve => later(() => resolve(made()), wait)) : Promise.resolve(made())
            })
        }

        const rewriteFetch = (props, rewrite) => {
            const test = props === '' ? () => true : requestTest(props)
            wrap('fetch', (args, proceed) => {
                const result = proceed()
                if (!test(fetchDetails(args))) return result
                return result.then(original => {
                    if (original.type === 'opaque' || original.type === 'error') return original
                    return original.clone().text().then(text => {
                        const next = rewrite(text)
                        return next === text ? original : response(next, original)
                    }, () => original)
                })
            })
        }

        const trackXHR = (props, matchesAll, reset) => {
            const test = props === '' && matchesAll ? () => true : requestTest(props)
            const tracked = new WeakMap()
            wrap('XMLHttpRequest.prototype.open', (args, proceed, request) => {
                reset?.(request)
                const result = proceed()
                let url = String(args[1])
                try { url = new URL(url, document.baseURI).href } catch {}
                const details = {method: String(args[0]).toUpperCase(), url}
                if (test(details)) tracked.set(request, details)
                else tracked.delete(request)
                return result
            })
            return tracked
        }

        const decode = (request, text) => {
            switch (request.responseType) {
            case 'json': try { return text === '' ? {} : parseJSON(text) } catch { return null }
            case 'arraybuffer': return new TextEncoder().encode(text).buffer
            case 'blob': return new Blob([text])
            case 'document': return new DOMParser().parseFromString(text, 'text/html')
            default: return text
            }
        }

        const preventXHR = (props, directive, isTrusted) => {
            // A page can use the same request again for another address.
            const made = new WeakMap()
            const tracked = trackXHR(props, false, request => {
                for (const name of made.get(request) ?? []) delete request[name]
                made.delete(request)
            })
            wrap('XMLHttpRequest.prototype.send', (args, proceed, request) => {
                const details = tracked.get(request)
                if (!details) return proceed()
                const text = body(directive, isTrusted)
                const values = {
                    readyState: 4, status: 200, statusText: 'OK', responseURL: details.url, response: decode(request, text),
                }
                if (request.responseType === '' || request.responseType === 'text') values.responseText = text
                for (const name in values) defineProperty(request, name, {configurable: true, value: values[name]})
                made.set(request, Object.keys(values))
                const announce = () => {
                    request.dispatchEvent(new Event('readystatechange'))
                    for (const name of ['load', 'loadend']) {
                        request.dispatchEvent(new ProgressEvent(name, {loaded: text.length, total: text.length}))
                    }
                }
                Promise.resolve().then(announce)
            })
        }

        const rewriteXHR = (props, rewrite) => {
            const tracked = trackXHR(props, true)
            for (const name of ['response', 'responseText']) {
                const known = getOwnPropertyDescriptor(XMLHttpRequest.prototype, name)
                defineProperty(XMLHttpRequest.prototype, name, {...known, get() {
                    const value = apply(known.get, this, [])
                    const details = tracked.get(this)
                    if (!details || this.readyState !== 4) return value
                    const isJSON = this.responseType === 'json' && isObject(value)
                    if (!isJSON && typeof value !== 'string') return value
                    const text = isJSON ? writeJSON(value) : value
                    if (details.before !== text) {
                        details.before = text
                        details.after = rewrite(text)
                    }
                    if (details.after === text) return value
                    return isJSON ? decode(this, details.after) : details.after
                }})
            }
        }

        // MARK: Objects

        const children = (value, name) => {
            if (name === '[]' || name === '[-]') return Array.isArray(value) ? [...value.keys()] : []
            if (name === '*' || name === '{}' || name === '{-}') return isObject(value) ? ownKeys(value) : []
            return isObject(value) && own(value, name) ? [name] : []
        }
        const has = (value, path) => path.length === 0
            || children(value, path[0]).some(key => has(value[key], path.slice(1)))
        const remove = (value, path) => {
            const [name, ...rest] = path
            // Backwards, so that removing an item leaves the positions of the others to visit.
            for (const key of children(value, name).reverse()) {
                if (rest.length > 0 && name !== '[-]' && name !== '{-}') remove(value[key], rest)
                else if (!has(value[key], rest)) continue
                else if (Array.isArray(value)) value.splice(key, 1)
                else delete value[key]
            }
        }
        const pruner = (paths = '', needed = '') => {
            const parse = text => split(text, /\s+/).filter(Boolean).map(path => split(path, '.'))
            const removed = parse(paths)
            const conditions = parse(needed)
            return value => {
                if (isObject(value) && conditions.every(path => has(value, path))) {
                    for (const path of removed) remove(value, path)
                }
                return value
            }
        }
        const textPruner = (paths, needed) => {
            const prune = pruner(paths, needed)
            return text => { try { return writeJSON(prune(parseJSON(text))) } catch { return text } }
        }

        // MARK: Scriptlets

        const delayTest = (text = '') => {
            const isInverted = text[0] === '!'
            const range = exec(/^!?(\d+)(?:-(\d+))?$/, text)
            if (!range) return () => true
            const least = Number(range[1])
            const most = range[2] ? Number(range[2]) : least
            return delay => (delay >= least && delay <= most) !== isInverted
        }
        const preventTimer = (name, needle = '', delay = '') => {
            if (needle === '' && delay === '') return
            const isNeedle = pattern(needle)
            const isDelay = delayTest(delay)
            wrap(name, (args, proceed) => {
                if (isNeedle(textOf(args[0])) && isDelay(Math.floor(Number(args[1]) || 0))) args[0] = noop
                return proceed()
            })
        }
        const adjustTimer = (name, needle, delay = '', factor = '') => {
            const isNeedle = pattern(needle)
            const expected = delay === '*' ? undefined : Number(delay) || 1000
            // The limits come from the filter syntax: fifty times faster or slower, or a thousandth.
            const scale = Math.min(Math.max(Number(factor) || 0.05, 0.001), 50)
            wrap(name, (args, proceed) => {
                const isDelay = expected === undefined || Number(args[1]) === expected
                if (isDelay && isNeedle(textOf(args[0]))) args[1] = Number(args[1]) * scale
                return proceed()
            })
        }
        const setConstant = (path, text, isTrusted) => {
            const made = constant(text, isTrusted)
            if (!made) return
            const [value] = made
            const differs = other => other !== undefined && other !== null && value !== undefined && value !== null
                && typeof other !== typeof value
            reach(window, path, (owner, name) => {
                if (differs(owner[name])) return
                const known = getOwnPropertyDescriptor(owner, name)
                if (known?.configurable === false) {
                    if (known.writable) owner[name] = value
                    return
                }
                // A value of another kind means that the page uses the name for something else.
                let other
                defineProperty(owner, name, {
                    configurable: true,
                    enumerable: known?.enumerable ?? true,
                    get: () => other ? other[0] : value,
                    set(next) { if (other || differs(next)) other = [next] },
                })
            })
        }
        const setAttributeOn = (selector, name, value, isTrusted) => {
            const copied = exec(/^\[([^\]]+)\]$/, value)
            if (!isTrusted && !copied && !isHarmless(value)) return
            onChange(() => {
                for (const element of elements(selector)) {
                    const next = copied ? getAttribute(element, copied[1]) : value
                    if (next !== null && getAttribute(element, name) !== next) setAttribute(element, name, next)
                }
            })
        }
        const removeTokens = (names, selector, when, fallback, action) => {
            const list = split(names, /\s*\|\s*/).filter(Boolean)
            const target = selector || list.map(fallback).join()
            onChange(() => { for (const element of elements(target)) for (const name of list) action(element, name) },
                includes(when, 'stay'))
        }

        const scriptlets = {
            'abort-on-property-read': path => trap(path, {read: abort}),
            'abort-on-property-write': path => trap(path, {write: abort}),
            'abort-current-script'(path, needle, context) {
                const isNeedle = pattern(needle)
                const isContext = pattern(context)
                const check = () => {
                    const script = document.currentScript
                    if (!script || (context && !isContext(script.src)) || !isNeedle(script.textContent)) return
                    abort()
                }
                trap(path, {read: check, write: check})
            },
            'abort-on-stack-trace'(path, needle) {
                const isNeedle = pattern(needle)
                const check = () => { if (isNeedle(stack())) abort() }
                trap(path, {read: check, write: check})
            },
            'set-constant': (path, value) => setConstant(path, value, false),
            'trusted-set-constant': (path, value) => setConstant(path, value, true),
            'prevent-addEventListener'(type = '', needle = '', ...rest) {
                if (type === '' && needle === '') return
                const isType = pattern(type)
                const isNeedle = pattern(needle)
                const {elements: selector} = pairs(rest)
                const isTarget = target => !selector || (target === window && selector === 'window')
                    || (target === document && selector === 'document')
                    || (target instanceof Element && elementMatches(target, selector))
                wrap('EventTarget.prototype.addEventListener', (args, proceed, target) => {
                    if (isType(String(args[0])) && isNeedle(textOf(args[1])) && isTarget(target ?? window)) return
                    return proceed()
                })
            },
            'prevent-setTimeout': (needle, delay) => preventTimer('setTimeout', needle, delay),
            'prevent-setInterval': (needle, delay) => preventTimer('setInterval', needle, delay),
            'prevent-requestAnimationFrame': needle => preventTimer('requestAnimationFrame', needle),
            'adjust-setTimeout': (needle, delay, factor) => adjustTimer('setTimeout', needle, delay, factor),
            'adjust-setInterval': (needle, delay, factor) => adjustTimer('setInterval', needle, delay, factor),
            'prevent-window-open'(needle, delay = '') {
                const isNeedle = pattern(needle)
                wrap('open', (args, proceed) => {
                    if (!isNeedle(args.map(String).join(' '))) return proceed()
                    if (delay === '') return null
                    // Some pages check for a real window. An empty frame is one, and it loads nothing.
                    const frame = document.createElement('iframe')
                    frame.style.cssText = 'position: fixed; top: -1px; width: 1px; height: 1px; border: 0; visibility: hidden'
                    document.documentElement.append(frame)
                    later(() => frame.remove(), (Number(delay) || 0) * 1000)
                    return frame.contentWindow
                })
            },
            'href-sanitizer'(selector, source = 'text') {
                const steps = split(source, /\s+/)
                const find = link => {
                    let value = link.href
                    for (const step of steps) {
                        if (step === 'text') value = replace(link.textContent, /^[^\x21-\x7e]+|[^\x21-\x7e]+$/g, '')
                        else if (step[0] === '[') value = getAttribute(link, slice(step, 1, -1)) ?? ''
                        else if (step[0] === '?') value = new URL(value, document.baseURI).searchParams.get(slice(step, 1)) ?? ''
                        else if (step === '-base64') value = atob(value)
                        else return
                    }
                    // Shortened text is not an address.
                    if (value === '' || includes(value, '…') || exec(/\s/, value)) return
                    const url = new URL(value)
                    return url.protocol === 'https:' || url.protocol === 'http:' ? url.href : undefined
                }
                onChange(() => {
                    for (const link of elements(selector)) {
                        let url
                        try { url = find(link) } catch {}
                        if (url && link.href !== url) setAttribute(link, 'href', url)
                    }
                })
            },
            'remove-cookie'(needle, ...rest) {
                const isName = pattern(needle)
                const clear = () => {
                    const host = location.hostname
                    const domains = ['']
                    for (let part = host; includes(part, '.'); part = slice(part, indexOf(part, '.') + 1)) {
                        domains.push(`; domain=${part}`)
                    }
                    for (const [name] of readCookies()) {
                        if (!isName(name)) continue
                        for (const domain of domains) for (const path of ['', '; path=/']) {
                            writeCookie(`${name}=; expires=Thu, 01 Jan 1970 00:00:00 GMT${domain}${path}`)
                        }
                    }
                }
                clear()
                listen(window, 'load', clear)
                listen(window, 'beforeunload', clear)
                for (const type of split(pairs(rest).when ?? '', /\s+/)) if (type) listen(document, type, clear)
            },
            'set-cookie': (name, value = '', path = '', ...rest) => setCookie(name, value, '', path, pairs(rest), false),
            'trusted-set-cookie': (name, value = '', expires = '', path = '', ...rest) =>
                setCookie(name, value, expires, path, pairs(rest), true),
            'set-local-storage-item': (key, value = '') => setStorage('localStorage', key, value, false),
            'set-session-storage-item': (key, value = '') => setStorage('sessionStorage', key, value, false),
            'trusted-set-local-storage-item': (key, value = '') => setStorage('localStorage', key, value, true),
            'trusted-set-session-storage-item': (key, value = '') => setStorage('sessionStorage', key, value, true),
            'prevent-xhr': (props, directive) => preventXHR(props, directive, false),
            'trusted-prevent-xhr': (props, directive) => preventXHR(props, directive, true),
            'prevent-fetch': (props, directive, type, ...rest) => preventFetch(props, directive, type, pairs(rest), false),
            'trusted-prevent-fetch': (props, directive, type, ...rest) =>
                preventFetch(props, directive, type, pairs(rest), true),
            'trusted-replace-fetch-response'(text = '', replacement = '', props = '') {
                if (text !== '') rewriteFetch(props, replacing(text === '*' ? '/^.*$/s' : text, replacement))
            },
            'trusted-replace-xhr-response'(text = '', replacement = '', props = '') {
                if (text !== '') rewriteXHR(props, replacing(text === '*' ? '/^.*$/s' : text, replacement))
            },
            'json-prune'(paths, needed) {
                const prune = pruner(paths, needed)
                wrap('JSON.parse', (_, proceed) => prune(proceed()))
                wrap('Response.prototype.json', (_, proceed) => proceed().then(prune))
            },
            'json-prune-fetch-response': (paths, needed, ...rest) =>
                rewriteFetch(pairs(rest).propsToMatch ?? '', textPruner(paths, needed)),
            'json-prune-xhr-response': (paths, needed, ...rest) =>
                rewriteXHR(pairs(rest).propsToMatch ?? '', textPruner(paths, needed)),
            'remove-node-text'(name, needle, ...rest) {
                const isNeedle = pattern(needle)
                const isCondition = pattern(pairs(rest).condition)
                rewriteText(name, text => isNeedle(text) && isCondition(text), () => '')
            },
            'trusted-replace-node-text'(name, needle, replacement = '', ...rest) {
                rewriteText(name, pattern(pairs(rest).condition), replacing(needle, replacement))
            },
            'remove-attr': (names, selector = '', when = '') => removeTokens(names, selector, when, name => `[${name}]`,
                (element, name) => removeAttribute(element, name)),
            'remove-class': (names, selector = '', when = '') => removeTokens(names, selector, when, name => `.${name}`,
                (element, name) => element.classList.remove(name)),
            'set-attr': (selector, name, value = '') => setAttributeOn(selector, name, value, false),
            'trusted-set-attr': (selector, name, value = '') => setAttributeOn(selector, name, value, true),
            'prevent-refresh'() {
                for (const element of elements('meta[http-equiv="refresh" i]')) element.remove()
            },
            'disable-newtab-links'() {
                listen(document, 'click', event => {
                    const link = event.target instanceof Element && closest(event.target, 'a[target="_blank"]')
                    if (link) event.preventDefault()
                }, true)
            },
            'noeval': () => wrap('eval', noop),
            'noeval-if'(needle) {
                const isNeedle = pattern(needle)
                wrap('eval', (args, proceed) => isNeedle(String(args[0])) ? undefined : proceed())
            },
            'nowebrtc'() {
                for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection']) {
                    if (!(name in window)) continue
                    const stub = function() {}
                    for (const method of ['addEventListener', 'removeEventListener', 'close', 'addIceCandidate']) {
                        stub.prototype[method] = noop
                    }
                    for (const method of ['createOffer', 'createAnswer', 'setLocalDescription', 'setRemoteDescription']) {
                        stub.prototype[method] = () => Promise.resolve({})
                    }
                    stub.prototype.createDataChannel = () => ({close: noop, send: noop})
                    window[name] = stub
                }
            },
            'prevent-bab'() {
                const isDetector = text => exec(/blockadblock|babasbm|\.bab_elementid|getItem\('babn'\)/i, text) !== null
                wrap('eval', (args, proceed) => isDetector(String(args[0])) ? undefined : proceed())
                wrap('setTimeout', (args, proceed) => {
                    if (isDetector(textOf(args[0]))) args[0] = noop
                    return proceed()
                })
            },
            'nofab'() {
                class Detector {
                    check() { return true }
                    clearEvent() { return this }
                    emitEvent() { return this }
                    on(isDetected, action) { return isDetected ? this : this.onNotDetected(action) }
                    onDetected() { return this }
                    onNotDetected(action) { if (typeof action === 'function') action(); return this }
                    setOption() { return this }
                }
                const instance = new Detector()
                for (const [name, value] of [
                    ['FuckAdBlock', Detector], ['BlockAdBlock', Detector], ['SniffAdBlock', Detector],
                    ['fuckAdBlock', instance], ['blockAdBlock', instance], ['sniffAdBlock', instance],
                ]) defineProperty(window, name, {configurable: true, get: () => value, set: noop})
            },
            'popads-dummy'() {
                for (const name of ['PopAds', 'popns']) {
                    const value = {}
                    defineProperty(window, name, {configurable: true, get: () => value, set: noop})
                }
            },
            'trusted-suppress-native-method'(path, signature = '', how = 'abort', trace = '') {
                const tests = split(signature, /\s*\|\s*/).map(part => pattern(part))
                const isTrace = pattern(trace)
                wrap(path, (args, proceed) => {
                    const isMatch = tests.every((test, index) => index < args.length ? test(textOf(args[index])) : signature === '')
                    if (!isMatch || (trace && !isTrace(stack()))) return proceed()
                    if (how === 'abort') abort()
                })
            },
            'trusted-prevent-dom-bypass'(path, targets = '') {
                // A page can take clean built-ins from a new frame. Give the frame this window's instead.
                wrap(path, (args, proceed) => {
                    const result = proceed()
                    for (const element of args) {
                        const inner = element instanceof HTMLIFrameElement ? element.contentWindow : null
                        if (!inner) continue
                        try {
                            if (targets === '') defineProperty(element, 'contentWindow', {value: window})
                            for (const target of split(targets, /\s+/).filter(Boolean)) {
                                const [from, name] = find(window, target) ?? []
                                const [to] = find(inner, target) ?? []
                                if (from && to) to[name] = from[name]
                            }
                        } catch {}
                    }
                    return result
                })
            },
            'trusted-replace-argument'(path, position, text, ...rest) {
                const swap = exec(/^repl:\/(.+)\/(.*)\/([a-z]*)$/s, text)
                const [value] = swap ? [] : constant(text, true)
                const {condition} = pairs(rest)
                const isCondition = pattern(condition)
                wrap(path, (args, proceed) => {
                    const index = Number(position) < 0 ? args.length + Number(position) : Number(position)
                    const known = args[index]
                    if (!condition || isCondition(textOf(known))) {
                        args[index] = swap ? replace(String(known), new RegExp(swap[1], swap[3]), swap[2]) : value
                    }
                    return proceed()
                })
            },
        }

        for (const [name, ...args] of calls) {
            // One rule that does not fit the page must not stop the others.
            try { scriptlets[name](...args) } catch {}
        }
        })
        """#
}
