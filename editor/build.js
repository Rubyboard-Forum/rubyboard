const fs = require("node:fs");
const esbuild = require("esbuild");

// A browser receives the bundle without the rest of the source archive.
const notices = ["../LICENSE", "NOTICES"].map((file) => fs.readFileSync(file, "utf8").trimEnd());
esbuild.buildSync({
  entryPoints: ["visual.js"],
  bundle: true,
  minify: true,
  target: "es2020",
  outfile: "../public/visual.js",
  footer: { js: "/*!\n" + notices.join("\n\n") + "\n*/" },
});
