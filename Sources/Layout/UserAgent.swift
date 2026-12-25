/// Initial HTML presentation. Author declarations can override these rules.
let userAgentCSS = """
    html,body,article,aside,section,main,nav,header,footer,div,figure,figcaption,hgroup,address,pre,blockquote,form,fieldset,p,hr,h1,h2,h3,h4,h5,h6,dir,menu,ol,ul,dl,dt,dd,details,summary,center { display:block }
    li { display:list-item }
    base,head,link,meta,script,style,template,title { display:none }
    body { margin:8px }
    dialog { display:block; position:absolute; inset-inline-start:0; inset-inline-end:0; width:fit-content; height:fit-content; margin:auto; border:solid; padding:1em; background-color:white; color:black }
    dialog:not([open]) { display:none }
    dialog:modal { position:fixed; inset:0; max-width:calc(100% - 6px - 2em); max-height:calc(100% - 6px - 2em); overflow:auto }
    :not(:root):fullscreen { position:fixed !important; inset:0 !important; margin:0 !important; box-sizing:border-box !important; min-width:0 !important; max-width:none !important; min-height:0 !important; max-height:none !important; width:100% !important; height:100% !important; transform:none !important; object-fit:contain }
    video { object-fit:contain }
    iframe:fullscreen { border:none !important; padding:0 !important }
    :not(:root):fullscreen::backdrop { background-color:black }
    ::backdrop { display:block; position:fixed; inset:0 }
    dialog::backdrop { background-color:rgba(0,0,0,0.1) }
    [popover]:not(:popover-open):not(dialog[open]) { display:none }
    dialog:popover-open { display:block }
    [popover] { position:fixed; inset:0; width:fit-content; height:fit-content; margin:auto; border:solid; padding:.25em; overflow:auto; background-color:white; color:black }
    :popover-open:not(:modal):not(:fullscreen)::backdrop { background-color:transparent; pointer-events:none !important }
    [hidden]:not(embed) { display:none }
    input[type=hidden i] { display:none !important }
    slot { display:contents }
    [dir=ltr i] { direction:ltr }
    [dir=rtl i] { direction:rtl }
    center,caption { text-align:center }
    p,dir,menu,ol,ul,dl,pre,blockquote,figure { margin-top:1em; margin-bottom:1em }
    :is(dir,dl,menu,ol,ul) dir,:is(dir,dl,menu,ol,ul) dl,:is(dir,dl,menu,ol,ul) menu,:is(dir,dl,menu,ol,ul) ol,:is(dir,dl,menu,ol,ul) ul { margin-top:0; margin-bottom:0 }
    blockquote,figure { margin-left:40px; margin-right:40px }
    hr { color:gray; border:1px inset; margin-top:.5em; margin-bottom:.5em; margin-left:auto; margin-right:auto; overflow:hidden }
    hr[color],hr[noshade] { border-style:solid; background-color:currentcolor }
    dir,menu,ol,ul { padding-inline-start:40px; counter-reset:list-item }
    ol { list-style-type:decimal }
    dir,menu,ul { list-style-type:disc }
    :is(dir,menu,ol,ul) dir,:is(dir,menu,ol,ul) menu,:is(dir,menu,ol,ul) ul { list-style-type:circle }
    :is(dir,menu,ol,ul) :is(dir,menu,ol,ul) dir,:is(dir,menu,ol,ul) :is(dir,menu,ol,ul) menu,:is(dir,menu,ol,ul) :is(dir,menu,ol,ul) ul { list-style-type:square }
    details > summary:first-of-type { display:list-item; counter-increment:list-item 0; list-style:disclosure-closed inside }
    details[open] > summary:first-of-type { list-style-type:disclosure-open }
    dd { margin-left:40px }
    h1 { font-size:2em; margin-top:.67em; margin-bottom:.67em }
    h2 { font-size:1.5em; margin-top:.83em; margin-bottom:.83em }
    h3 { font-size:1.17em; margin-top:1em; margin-bottom:1em }
    h4 { margin-top:1.33em; margin-bottom:1.33em }
    h5 { font-size:.83em; margin-top:1.67em; margin-bottom:1.67em }
    h6 { font-size:.67em; margin-top:2.33em; margin-bottom:2.33em }
    th,h1,h2,h3,h4,h5,h6 { font-weight:bold }
    strong,b { font-weight:bolder }
    i,em,address,cite,dfn,var { font-style:italic }
    small { font-size:smaller }
    big { font-size:larger }
    sub { font-size:smaller; vertical-align:sub }
    sup { font-size:smaller; vertical-align:super }
    mark { background-color:yellow; color:black }
    a[href] { color:#0000ee; text-decoration:underline }
    svg a[href] { color:inherit; text-decoration:none }
    u,ins { text-decoration:underline }
    s,strike,del { text-decoration:line-through }
    abbr[title],acronym[title] { text-decoration:underline dotted }
    pre,code,kbd,samp,tt { font-family:monospace }
    pre { white-space:pre }
    nobr { white-space:nowrap }
    table { display:table; box-sizing:border-box; border-spacing:2px; text-indent:0 }
    thead,tbody,tfoot,table > tr { vertical-align:middle }
    tr,td,th { vertical-align:inherit }
    th { text-align:match-parent }
    td,th { display:table-cell }
    tbody { display:table-row-group }
    thead { display:table-header-group }
    tfoot { display:table-footer-group }
    tr { display:table-row }
    col { display:table-column }
    colgroup { display:table-column-group }
    caption { display:table-caption }
    iframe { border:2px inset }
    button,input[type=submit i],input[type=reset i],input[type=button i],meter,progress,select { user-select:none }
    button,input,select,textarea { display:inline-block; box-sizing:border-box; font:13.3333px Arial; color:black; background-color:#efefef; border:2px solid #767676; padding:1px 6px; text-align:center; text-indent:0; letter-spacing:normal; word-spacing:0px; text-transform:none; text-shadow:none }
    input:not(:is([type=hidden i],[type=date i],[type=month i],[type=week i],[type=time i],[type=datetime-local i],[type=number i],[type=range i],[type=color i],[type=checkbox i],[type=radio i],[type=file i],[type=submit i],[type=image i],[type=reset i],[type=button i])),textarea { box-sizing:content-box; background-color:white; padding:1px 2px; text-align:start; cursor:text }
    ::placeholder { color:#545454 }
    textarea { font-family:monospace; border-width:1px; padding:2px; white-space:pre-wrap }
    input[type=checkbox i] { margin:3px 3px 3px 4px; padding:0; border:0; background-color:transparent }
    input[type=radio i] { margin:3px 3px 0 5px; padding:0; border:0; background-color:transparent }
    input[type=range i] { margin:2px; padding:0; border:0; background-color:transparent; user-select:none }
    select { padding:0; border:1px solid #767676; background-color:white; line-height:normal; text-align:left; white-space:nowrap }
    select optgroup { font-weight:bold }
    select option { font-weight:normal }
    select option:checked { background-color:#0061c7; color:white }
    select:disabled option:checked, select option:disabled:checked { background-color:#ddd }
    select:disabled option, select:disabled optgroup, select option:disabled, select optgroup:disabled { color:#767676 }
    """
