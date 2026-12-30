#!/usr/bin/env node
import {execFile} from "node:child_process";
import {access} from "node:fs/promises";
import path from "node:path";
import {promisify} from "node:util";
import semver from "semver";

const execFileAsync = promisify(execFile);

export class ToolError extends Error {
  constructor(message, exitCode = 3) {
    super(message);
    this.exitCode = exitCode;
  }
}

export async function run(command, args, options = {}) {
  try {
    return await execFileAsync(command, args, {
      maxBuffer: 20 * 1024 * 1024,
      cwd: process.env.INIT_CWD || process.cwd(),
      ...options,
    });
  } catch (error) {
    const detail = [error.stderr, error.message].filter(Boolean).join("\n");
    throw new ToolError(`${command} ${args.join(" ")} failed${detail ? `: ${detail.trim()}` : ""}`);
  }
}

async function exists(file) {
  try {
    await access(file);
    return true;
  } catch {
    return false;
  }
}

export async function nearestLockfile(startDir) {
  let directory = path.resolve(startDir);
  while (true) {
    const lockfile = path.join(directory, "yarn.lock");
    if (await exists(lockfile)) return {projectRoot: directory, lockfile};
    const parent = path.dirname(directory);
    if (parent === directory) break;
    directory = parent;
  }
  throw new ToolError(`No yarn.lock found at or above: ${startDir}`, 4);
}

export function normalizeRange(rawRange) {
  const normalized = rawRange.trim().replace(/\s*,\s*/g, " ");
  if (!semver.validRange(normalized)) {
    throw new ToolError(`Invalid semver range: ${rawRange}`, 2);
  }
  return normalized;
}

export function parseWhyRecords(output) {
  const text = output.trim();
  if (!text) throw new ToolError("yarn why produced no JSON records", 4);
  const parse = (chunk, label) => {
    try {
      return JSON.parse(chunk);
    } catch {
      throw new ToolError(`Invalid JSON from ${label}`, 2);
    }
  };
  const records = text.startsWith("{") && text.endsWith("}")
    ? [parse(text, "yarn why output")]
    : text.split("\n").filter(Boolean).map((line, index) => parse(line, `yarn why record ${index + 1}`));
  if (!records.length) throw new ToolError("yarn why produced no JSON records", 4);
  return records;
}

export function resolvedLocators(records, packageName) {
  const locators = new Set();
  const visit = value => {
    if (!value || typeof value !== "object") return;
    const locator = value.locator ?? value.value?.locator;
    if (typeof locator === "string" && locator.startsWith(`${packageName}@`)) locators.add(locator);
    for (const child of Object.values(value)) visit(child);
  };
  records.forEach(visit);
  return [...locators].sort();
}

export function locatorVersions(locators) {
  const versions = new Set();
  for (const locator of locators) {
    const decoded = decodeURIComponent(locator);
    const matches = [...decoded.matchAll(/(?:^|[@#:])npm:([^#]+)/g)];
    const version = matches.at(-1)?.[1];
    if (!version) throw new ToolError(`Cannot determine npm version from locator: ${locator}`, 4);
    versions.add(version);
  }
  return [...versions].sort();
}

export async function verify({packageName, range, cwd}, runCommand = run) {
  if (!packageName || !range) {
    throw new ToolError("Usage: verify.mjs --package <name> --range <semver-range> [--cwd <path>]", 2);
  }
  const normalizedRange = normalizeRange(range);
  const {projectRoot, lockfile} = await nearestLockfile(cwd);
  await runCommand("yarn", ["install", "--immutable"], {cwd: projectRoot});
  const {stdout} = await runCommand("yarn", ["why", "-R", "--json", packageName], {cwd: projectRoot});
  const locators = resolvedLocators(parseWhyRecords(stdout), packageName);
  const versions = locatorVersions(locators);
  if (!versions.length) throw new ToolError(`No resolved npm versions found for ${packageName}`, 4);
  const invalidVersion = versions.find(version => !semver.valid(version));
  if (invalidVersion) throw new ToolError(`Invalid resolved npm version for ${packageName}: ${invalidVersion}`, 4);
  const vulnerable = versions.filter(version => semver.satisfies(version, normalizedRange));
  return {
    projectRoot,
    lockfile,
    package: packageName,
    range: normalizedRange,
    locators,
    versions,
    vulnerable,
    passed: vulnerable.length === 0,
  };
}

function parseArgs(argv) {
  const readFlag = flag => {
    const index = argv.indexOf(flag);
    const value = index === -1 ? undefined : argv[index + 1];
    if (index !== -1 && (!value || value.startsWith("--"))) {
      throw new ToolError(`Missing value for ${flag}`, 2);
    }
    return value;
  };
  return {
    packageName: readFlag("--package"),
    range: readFlag("--range"),
    cwd: readFlag("--cwd") ?? (process.env.INIT_CWD || process.cwd()),
  };
}

async function main() {
  const result = await verify(parseArgs(process.argv.slice(2)));
  console.log(JSON.stringify(result, null, 2));
  if (!result.passed) process.exit(1);
}

if (process.argv[1] === new URL(import.meta.url).pathname) {
  main().catch(error => {
    console.error(error.message);
    process.exit(error.exitCode ?? 3);
  });
}
