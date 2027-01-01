// The site on this Mac, with the headers of vercel.json: node site/serve.mjs, then http://127.0.0.1:4797
import http from "node:http"; import fs from "node:fs"; import path from "node:path";
const root = import.meta.dirname, pub = path.join(root, "public");
const H = Object.fromEntries(JSON.parse(fs.readFileSync(root + "/vercel.json")).headers[0].headers.map(h => [h.key, h.value]));
const T = { ".html": "text/html; charset=utf-8", ".css": "text/css", ".js": "text/javascript", ".png": "image/png", ".zip": "application/zip" };
http.createServer((q, r) => { let p = path.join(pub, path.normalize(new URL(q.url, "http://x").pathname)); if (p.endsWith("/")) p += "index.html"; fs.readFile(p, (e, d) => { r.writeHead(e ? 404 : 200, { ...H, "content-type": T[path.extname(p)] || "text/plain" }); r.end(e ? "no" : d); }); }).listen(4797, "127.0.0.1");
