// Draws the boards of this folder without the design canvas, and saves them as screens/<board>.png.
//
//   node agent/design/file-views/render.js [<board>...]    all boards when none is named
//
// A board is a template with {{values}}, <sc-if>, <sc-for> and <dc-import>, and a class that gives the
// values. This fills in the template once. Clicks do nothing.
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

const chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const boards = JSON.parse(fs.readFileSync(path.join(__dirname, "canvas.json"))).boards;
const screens = path.join(__dirname, "screens");
const work = fs.mkdtempSync(path.join(os.tmpdir(), "file-views-"));

const escape = (value) =>
  String(value).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/"/g, "&quot;");

function lookUp(values, name) {
  if (name === "true" || name === "false") return name === "true";
  return name.split(".").reduce((value, key) => value?.[key], values);
}

function fillHoles(text, values) {
  return text.replace(/\son\w+="\{\{[^}]*\}\}"/g, "").replace(/\{\{\s*([\w.$]+)\s*\}\}/g, (_, name) => {
    const value = lookUp(values, name);
    if (value === undefined) throw Error(`nothing fills {{${name}}}`);
    return value === null || value === false ? "" : escape(value);
  });
}

function endOf(tag, template, start) {
  const tags = new RegExp(`<(/?)${tag}\\b`, "g");
  tags.lastIndex = start;
  let depth = 0;
  for (let match; (match = tags.exec(template)); ) {
    depth += match[1] ? -1 : 1;
    if (depth === 0) return match.index;
  }
  throw Error(`<${tag}> never ends`);
}

function render(template, values) {
  let html = "";
  for (let match; (match = /<(sc-for|sc-if|dc-import)\b([^>]*)>/.exec(template)); ) {
    const [opening, tag, written] = match;
    html += fillHoles(template.slice(0, match.index), values);
    const end = endOf(tag, template, match.index);
    const inner = template.slice(match.index + opening.length, end);
    const attributes = Object.fromEntries([...written.matchAll(/([\w-]+)="([^"]*)"/g)].map((m) => [m[1], m[2]]));
    const value = (name) => lookUp(values, attributes[name].replace(/[{}\s]/g, ""));
    if (tag === "sc-if") {
      if (value("value")) html += render(inner, values);
    } else if (tag === "sc-for") {
      for (const item of value("list") ?? []) html += render(inner, { ...values, [attributes.as]: item });
    } else {
      html += renderBoard(attributes.name, attributes);
    }
    template = template.slice(end + tag.length + 3);
  }
  return html + fillHoles(template, values);
}

function renderBoard(name, props) {
  const source = fs.readFileSync(path.join(__dirname, `${name}.dc.html`), "utf8");
  // The opening tag of the script holds the board's properties, whose quotes may contain ">".
  const script = source.slice(source.lastIndexOf("<script")).replace(/^<script[\s\S]*?\}'>|^<script[^>]*>/, "");
  const code = script.split("</script>")[0];
  const base = "class DCLogic { constructor(props) { this.props = props } setState() {} }";
  const Component = new Function(`${base}; ${code}; return Component`)();
  const template = source.split("<x-dc>")[1].split("</x-dc>")[0].replace(/<helmet>[\s\S]*<\/helmet>/, "");
  return render(template, new Component(props).renderVals());
}

async function save(name, triesLeft = 2) {
  const { w, h } = boards[`${name}.dc.html`];
  const page = path.join(work, `${name}.html`);
  const picture = path.join(screens, `${name}.png`);
  const style = "body { margin: 0 } input::placeholder { color: inherit; opacity: 1 }";
  fs.writeFileSync(page, `<!doctype html><meta charset="utf-8"><style>${style}</style>${renderBoard(name, {})}`);
  fs.rmSync(picture, { force: true });
  const browser = spawn(chrome, [
    "--headless=new", "--hide-scrollbars", "--force-device-scale-factor=1", "--no-first-run",
    `--user-data-dir=${path.join(work, name + triesLeft)}`, `--window-size=${w},${h}`, `--screenshot=${picture}`,
    `file://${page}`,
  ], { stdio: "ignore" });
  const timer = setTimeout(() => browser.kill("SIGKILL"), 10_000);
  await new Promise((resolve) => browser.on("exit", resolve));
  clearTimeout(timer);
  if (fs.existsSync(picture)) return;
  // Chrome sometimes hangs as it starts.
  if (triesLeft === 0) throw Error(`Chrome saved no picture of ${name}`);
  await save(name, triesLeft - 1);
}

(async () => {
  fs.mkdirSync(screens, { recursive: true });
  const names = process.argv.length > 2 ? process.argv.slice(2) : Object.keys(boards).map((b) => b.replace(".dc.html", ""));
  // Four at a time keeps the Mac usable.
  await Promise.all([0, 1, 2, 3].map(async () => {
    for (let name; (name = names.shift()); ) await save(name);
  }));
})()
  .catch((error) => { console.error(error.message); process.exitCode = 1; })
  .finally(() => fs.rmSync(work, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }));
