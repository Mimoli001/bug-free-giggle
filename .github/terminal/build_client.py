#!/usr/bin/env python3
"""Inline xterm.js + fit addon + Vazirmatn into client.template.html -> one self-contained HTML file."""
import base64, re, sys
nm, tpl, out = sys.argv[1:4]            # node_modules dir, template, output
rd  = lambda p: open(f"{nm}/{p}", encoding="utf-8").read()
b64 = lambda p: base64.b64encode(open(f"{nm}/{p}", "rb").read()).decode()
js  = lambda t: re.sub("</script", "<\\/script", t, flags=re.I)
html = open(tpl, encoding="utf-8").read()
repl = {
    "/*XTERM_CSS*/":    rd("@xterm/xterm/css/xterm.css"),
    "/*XTERM_JS*/":     js(rd("@xterm/xterm/lib/xterm.js")),
    "/*FIT_JS*/":       js(rd("@xterm/addon-fit/lib/addon-fit.js")),
    "/*FONT_REGULAR*/": b64("vazirmatn/fonts/webfonts/Vazirmatn-Regular.woff2"),
    "/*FONT_BOLD*/":    b64("vazirmatn/fonts/webfonts/Vazirmatn-Bold.woff2"),
}
for key, val in repl.items():
    if key not in html:
        sys.exit(f"build_client: placeholder {key} missing from template")
    html = html.replace(key, val)
for key in repl:
    if key in html:
        sys.exit(f"build_client: placeholder {key} remains after substitution")
open(out, "w", encoding="utf-8").write(html)
print(f"client.html: {len(html)//1024} KB")
