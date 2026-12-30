import test from "node:test";
import assert from "node:assert/strict";
import {mkdtemp, mkdir, writeFile} from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import {locatorVersions, nearestLockfile, normalizeRange, parseWhyRecords, resolvedLocators, ToolError, verify} from "../verify.mjs";

async function fixtureRoot() {
  const root = await mkdtemp(path.join(os.tmpdir(), "yarn-sec-patch-"));
  await mkdir(path.join(root, "apps", "web"), {recursive: true});
  await writeFile(path.join(root, "yarn.lock"), "# fixture\n");
  return root;
}

test("walks up to the nearest yarn.lock", async () => {
  const root = await fixtureRoot();
  assert.deepEqual(await nearestLockfile(path.join(root, "apps", "web")), {
    projectRoot: root,
    lockfile: path.join(root, "yarn.lock"),
  });
});

test("normalizes GitHub comma-separated semver ranges", () => {
  assert.equal(normalizeRange(">= 1.0.0, < 1.2.3"), ">= 1.0.0 < 1.2.3");
  assert.throws(() => normalizeRange("not-a-range"), error => error instanceof ToolError && error.exitCode === 2);
});

test("retains virtual and patched Yarn npm versions", () => {
  const records = [{value: "root@workspace:.", children: {
    "@scope/pkg@virtual:abc#npm:2.1.0": {value: {locator: "@scope/pkg@virtual:abc#npm:2.1.0"}, children: {}},
    "@scope/pkg@patch:npm%3A2.2.0#patch": {value: {locator: "@scope/pkg@patch:npm%3A2.2.0#patch"}, children: {}},
  }}];
  assert.deepEqual(locatorVersions(resolvedLocators(records, "@scope/pkg")), ["2.1.0", "2.2.0"]);
});

test("parses Yarn 4 single JSON why tree", () => {
  const tree = {value: "root@workspace:.", children: {"pkg@npm:2.0.0": {value: {locator: "pkg@npm:2.0.0"}, children: {}}}};
  assert.deepEqual(parseWhyRecords(JSON.stringify(tree)), [tree]);
});

test("fails verification when any resolved version satisfies comma-separated vulnerable range", async () => {
  const root = await fixtureRoot();
  const runCommand = async (command, args) => {
    if (command === "yarn" && args[0] === "why") {
      return {stdout: `${JSON.stringify({value: "root@workspace:.", children: {"lodash@npm:4.17.20": {value: {locator: "lodash@npm:4.17.20"}, children: {}}}})}\n`};
    }
    return {stdout: ""};
  };
  const result = await verify({packageName: "lodash", range: ">= 4.0.0, < 4.17.21", cwd: root}, runCommand);
  assert.equal(result.passed, false);
  assert.deepEqual(result.vulnerable, ["4.17.20"]);
});

test("passes verification when all resolved versions are outside the vulnerable range", async () => {
  const root = await fixtureRoot();
  const runCommand = async (command, args) => {
    if (command === "yarn" && args[0] === "why") {
      return {stdout: `${JSON.stringify({value: "root@workspace:.", children: {"lodash@npm:4.17.21": {value: {locator: "lodash@npm:4.17.21"}, children: {}}}})}\n`};
    }
    return {stdout: ""};
  };
  const result = await verify({packageName: "lodash", range: ">= 4.0.0, < 4.17.21", cwd: root}, runCommand);
  assert.equal(result.passed, true);
  assert.deepEqual(result.vulnerable, []);
});

test("fails rather than passing when Yarn reports no resolved versions", async () => {
  const root = await fixtureRoot();
  const runCommand = async () => ({stdout: `${JSON.stringify({value: "root@workspace:.", children: {}})}\n`});
  await assert.rejects(
    () => verify({packageName: "lodash", range: "<4.17.21", cwd: root}, runCommand),
    error => error instanceof ToolError && error.exitCode === 4,
  );
});

test("fails when resolved version is invalid semver", async () => {
  const root = await fixtureRoot();
  const runCommand = async (command, args) => {
    if (command === "yarn" && args[0] === "why") {
      return {stdout: `${JSON.stringify({value: "root@workspace:.", children: {"lodash@npm:not-semver": {value: {locator: "lodash@npm:not-semver"}, children: {}}}})}\n`};
    }
    return {stdout: ""};
  };
  await assert.rejects(
    () => verify({packageName: "lodash", range: "<4.17.21", cwd: root}, runCommand),
    /Invalid resolved npm version/,
  );
});
