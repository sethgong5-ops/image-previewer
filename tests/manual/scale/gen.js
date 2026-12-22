// Makes a pretend project to time the plugin on:
//   10,000 image constants (uuids) in 20 files, and 2,000 .tsx files that
//   each import five of them (one under another name) and use them.
// About 40 MB in all.
//
//   node tests/manual/scale/gen.js /tmp/scale
const fs = require("fs");
const path = require("path");

const out = process.argv[2];
if (!out) {
  console.error("usage: node gen.js <directory>");
  process.exit(1);
}
const src = path.join(out, "src");
fs.mkdirSync(src, { recursive: true });

const uuid = (i) => "a1b2c3d4-0000-4000-8000-" + String(i).padStart(12, "0");

for (let f = 0; f < 20; f++) {
  let s = "";
  for (let i = 0; i < 500; i++) s += `export const IMG_${f * 500 + i} = "${uuid(f * 500 + i)}";\n`;
  fs.writeFileSync(path.join(src, `c${f}.ts`), s);
}
for (let t = 0; t < 2000; t++) {
  const f = t % 20;
  const ids = [...Array(5)].map((_, i) => f * 500 + ((t * 5 + i) % 500));
  let s = `import { ${ids.map((x, i) => "IMG_" + x + (i == 4 ? " as Pic" : "")).join(", ")} } from "./c${f}";\n`;
  ids.forEach((x, i) => (s += `export const v${i} = ${i == 4 ? "Pic" : "IMG_" + x};\n`));
  for (let i = 0; i < 200; i++) s += `export function fn${i}(alpha: number, beta: string) { return alpha + beta.length + ${i} }\n`;
  fs.writeFileSync(path.join(src, `t${t}.tsx`), s);
}
console.log(`wrote 20 constants files and 2000 .tsx files to ${src}`);
