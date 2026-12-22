// SPDX-License-Identifier: Apache-2.0
//
// 7-day rule check (SPEC §15.9, §17.4) for an update between two git revisions, run before a
// weekly Dependabot update is merged:
//
//   node scripts/update-age.mjs <base rev> <head rev>
//
// Every Go module version that is new in go.mod and every npm package version that is new in
// web/package-lock.json (transitive ones included) must have been published at least 7 days ago,
// according to the Go module proxy and the npm registry. Exit 0: all old enough; exit 3: some are
// too new (listed on stdout, the update waits); exit 1: error (unknown publication time, network).
import { execFileSync } from "node:child_process";

const minAgeDays = 7;
const dayMs = 24 * 60 * 60 * 1000;
const goProxy = "https://proxy.golang.org";
const npmRegistry = "https://registry.npmjs.org";
const npmTarballPrefix = `${npmRegistry}/`;
const requestTimeoutMs = 30_000;
const exitTooNew = 3;

function show(rev, path) {
  try {
    return execFileSync("git", ["show", `${rev}:${path}`], { encoding: "utf8", maxBuffer: 256 << 20 });
  } catch {
    return ""; // the file does not exist in this revision
  }
}

function goRequires(text) {
  const out = new Map();
  let block = false;
  for (const raw of text.split("\n")) {
    const line = raw.replace(/\/\/.*$/, "").trim();
    if (line === "require (") block = true;
    else if (block && line === ")") block = false;
    else {
      const m = (block ? line : line.replace(/^require\s+/, "")).match(/^(\S+)\s+(v\S+)$/);
      if (m && (block || raw.trim().startsWith("require "))) out.set(m[1], m[2]);
    }
  }
  return out;
}

function npmPackages(text) {
  const out = new Map();
  if (!text) return out;
  for (const [key, pkg] of Object.entries(JSON.parse(text).packages ?? {})) {
    if (!key.includes("node_modules/") || pkg.link || !pkg.version) continue;
    if (!String(pkg.resolved ?? "").startsWith(npmTarballPrefix)) continue;
    out.set(`${key.slice(key.lastIndexOf("node_modules/") + "node_modules/".length)}@${pkg.version}`, {
      name: key.slice(key.lastIndexOf("node_modules/") + "node_modules/".length),
      version: pkg.version,
    });
  }
  return out;
}

async function getJSON(url) {
  const res = await fetch(url, { signal: AbortSignal.timeout(requestTimeoutMs) });
  if (!res.ok) throw new Error(`${url}: HTTP ${res.status}`);
  return res.json();
}

// The module proxy escapes upper-case letters as "!" + lower case.
const escapeModule = (path) => path.replace(/[A-Z]/g, (c) => `!${c.toLowerCase()}`);

async function goTime(mod, version) {
  const info = await getJSON(`${goProxy}/${escapeModule(mod)}/@v/${escapeModule(version)}.info`);
  return info.Time;
}

const npmDocs = new Map();
async function npmTime(name, version) {
  if (!npmDocs.has(name)) {
    npmDocs.set(name, getJSON(`${npmRegistry}/${name.replace("/", "%2f")}`));
  }
  return (await npmDocs.get(name)).time?.[version];
}

async function main() {
  const [base, head] = process.argv.slice(2);
  if (!base || !head) throw new Error("usage: node scripts/update-age.mjs <base rev> <head rev>");
  const checks = [];
  const oldGo = goRequires(show(base, "go.mod"));
  for (const [mod, version] of goRequires(show(head, "go.mod"))) {
    if (oldGo.get(mod) !== version) checks.push({ what: `${mod} ${version}`, time: () => goTime(mod, version) });
  }
  const oldNpm = npmPackages(show(base, "web/package-lock.json"));
  for (const [key, { name, version }] of npmPackages(show(head, "web/package-lock.json"))) {
    if (!oldNpm.has(key)) checks.push({ what: `${name}@${version}`, time: () => npmTime(name, version) });
  }
  const limit = Date.now() - minAgeDays * dayMs;
  const tooNew = [];
  for (const check of checks) {
    const time = await check.time();
    const published = Date.parse(time ?? "");
    if (Number.isNaN(published)) throw new Error(`${check.what}: no publication time`);
    if (published > limit) tooNew.push(`${check.what} (published ${new Date(published).toISOString()})`);
  }
  for (const line of tooNew) console.log(line);
  process.exitCode = tooNew.length > 0 ? exitTooNew : 0;
}

main().catch((err) => {
  console.error(err.message);
  process.exitCode = 1;
});
