#!/usr/bin/env node
// Repository-wide prose check. Run: node tools/lint-repo.js
//
// No em dashes or en dashes appear anywhere in text files that git tracks
// or would track: committed files and new files that no ignore rule
// covers, so a file is checked before its first commit.

const {execFileSync} = require("child_process");
const fs = require("fs");
const path = require("path");

const ROOT = path.join(__dirname, "..");

// The frozen legacy runtime, lockfiles, binary or generated vendor
// content, and the test files of the reference codecs are excluded.
// Everything else is held to the rule.
const EXCLUDED = [
  /^legacy\//,
  /^tests\/codec\/(brotli|zstd)\//,
  /^packaging\/licenses\//,
  /(^|\/)pnpm-lock\.yaml$/,
  /\.(png|jpg|jpeg|gif|ico|woff2?|ttf|otf|wasm|vsix|pdf|bin)$/i,
];

const listed = execFileSync("git", ["ls-files", "-z", "--cached", "--others", "--exclude-standard"], {cwd: ROOT, encoding: "utf8"})
  .split("\0")
  .filter((file) => file && !EXCLUDED.some((pattern) => pattern.test(file)));
// A file with changes is listed once per stage, so the list is deduplicated.
const files = [...new Set(listed)];

const failures = [];

for (const file of files) {
  const full = path.join(ROOT, file);
  let text;
  try {
    if (!fs.statSync(full).isFile()) continue;
    text = fs.readFileSync(full, "utf8");
  } catch {
    continue;
  }
  const lines = text.split("\n");
  lines.forEach((line, index) => {
    const where = `${file}:${index + 1}`;
    if (/[\u2013\u2014]/.test(line)) failures.push(`${where}: em or en dash`);
  });
}

if (failures.length > 0) {
  console.error(failures.join("\n"));
  console.error(`\n${failures.length} problem(s) found`);
  process.exit(1);
}
console.log(`Checked ${files.length} files`);
