// Builds the pages of cases.mjs and one page for each bundler. run.mjs copies this file next to its
// installed packages and runs it there: node build.mjs <output folder>
import fs from 'node:fs';
import path from 'node:path';
import {execFileSync} from 'node:child_process';
import {build} from 'esbuild';
import {compile} from 'svelte/compiler';
import {cases,platform} from './cases.mjs';
import {buildAlpineWorkbench} from './alpine-workbench.mjs';

const root=path.resolve(process.argv[2]);
const pages=[];
const put=(name,data)=>{
  fs.mkdirSync(path.dirname(name),{recursive:true});
  fs.writeFileSync(name,data);
};
function page(id,group,text,selector) {
  if(pages.some(p=>p.id===id)) throw Error('duplicate '+id);
  pages.push({id,group,expected:[text],...(selector?{selector}:{})});
  return root+'/'+id;
}
const html=(body='',script='app.js',type='text/javascript')=>
  `<!doctype html><meta charset=utf-8><title>Lab</title><div id=root>${body}</div><script type="${type}" src="${script}"></script>`;
fs.rmSync(root,{recursive:true,force:true});
const entries=[];
cases((...a)=>entries.push(a));
platform((...a)=>entries.push(a));
for(let [id,group,text,contents,body] of entries) {
  const dir=page(id,group,text);
  if(group==='Svelte legacy API') {
    put('Card.js',compile(contents,{filename:'Card.svelte',compatibility:{componentApi:4}}).js.code);
    contents="import Card from './Card.js';new Card({target:root})";
  }
  put(dir+'/index.html',html(body));
  await build({stdin:{contents:"const root=document.getElementById('root');\n"+contents,loader:'jsx',resolveDir:process.cwd()},
    bundle:true,minify:true,format:'iife',outfile:dir+'/app.js',define:{'process.env.NODE_ENV':'"production"'}});
}
put(root+'/fragment/news.html','<article>Loaded fragment</article>');
await buildAlpineWorkbench(page, put);
put(root+'/tag-manager/tag.js',`
  for(const entry of window.dataLayer)document.getElementById('root').textContent=entry.event+':'+entry.id;`);

// Each build has a real module boundary and a different application.
const cli=(name,args,cwd)=>execFileSync(path.resolve('node_modules/.bin/'+name),args,
  {cwd,timeout:90000,stdio:'inherit'});
for(const [tool,text,lib,expr] of [
  ['vite','USD 3.50','export function price(n){return "USD "+n.toFixed(2)}','price(3.5)'],
  ['webpack','6 seats','export const available=(n,used)=>(n-used)+" seats"','available(8,2)'],
  ['rollup','Cloudy','export const icons={cloud:"Cloudy"}','icons.cloud'],
  ['esbuild','AB','export const initials=s=>s.split(" ").map(w=>w[0]).join("")','initials("Ada Byrne")'],
  ['parcel','Light','export default n=>n<3?"Light":"Heavy"','weight(1)'],
]){
  const dir=page(tool,tool,text);
  const cwd=path.resolve('tool-'+tool);
  const binding=tool==='parcel'?'weight':'{'+expr.match(/^\w+/)[0]+'}';
  put(cwd+'/lib.js',lib);
  put(cwd+'/main.js',`import ${binding} from './lib.js';document.getElementById('root').textContent=${expr}`);
  put(cwd+'/index.html',html('','./main.js','module'));
  if(tool==='parcel') {
    cli(tool,['build','index.html','--no-source-maps','--no-autoinstall','--no-cache','--public-url','./','--dist-dir',dir],cwd);
  } else if(tool==='vite') {
    cli(tool,['build','--base','./','--outDir',dir],cwd);
  } else {
    put(dir+'/index.html',html('','./app.js','module'));
    if(tool==='webpack'){
      const {default:webpack}=await import('webpack');
      await new Promise((ok,no)=>webpack({context:cwd,entry:'./main.js',mode:'production',
        experiments:{outputModule:true},output:{module:true,path:dir,filename:'app.js'}},
        (err,stats)=>err||stats.hasErrors()?no(err||Error(stats.toString())):ok()));
    } else if(tool==='rollup'){
      const {rollup}=await import('rollup');
      const out=await rollup({input:cwd+'/main.js'});
      await out.write({format:'es',file:dir+'/app.js'});await out.close();
    } else await build({entryPoints:[cwd+'/main.js'],outfile:dir+'/app.js',format:'esm',bundle:true});
  }
}

const kit=page('kit','SvelteKit','Hydrated');
put('kit/package.json',JSON.stringify({type:'module',private:true}));
put('kit/vite.config.js',`import adapter from '@sveltejs/adapter-static';import {sveltekit} from '@sveltejs/kit/vite';export default {plugins:[sveltekit({adapter:adapter(),paths:{base:'/cases/kit'}})]};`);
put('kit/src/app.html','<!doctype html><html><head>%sveltekit.head%</head><body><div>%sveltekit.body%</div></body></html>');
put('kit/src/routes/+page.js','export const prerender=true;export const trailingSlash="always";');
put('kit/src/routes/+page.svelte',`<script>import {onMount} from 'svelte';let label='Loading';onMount(()=>{label='Hydrated'})</script><main id="root">{label}</main>`);
cli('vite',['build'],'kit');
fs.cpSync('kit/build',kit,{recursive:true});
put(root+'/index.json',JSON.stringify(pages,null,2));
