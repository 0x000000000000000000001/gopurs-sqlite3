import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, delimiter, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../", import.meta.url));
const compiler = resolve(process.env.GOPURS_ROOT || join(root, "../gopurs"));
const { findTypedCompiler } = await import(join(compiler, "tools/build/native-workspace.mjs"));
const workspace = mkdtempSync(join(tmpdir(), "gopurs-sqlite3-"));
console.log(`SQLite test workspace: ${workspace}`);
mkdirSync(join(workspace, "src"));
mkdirSync(join(workspace, "typed-bin"));
symlinkSync(findTypedCompiler(compiler, process.env.GOPURS_PURS), join(workspace, "typed-bin/purs"));
copyFileSync(join(root, "test/Test/Main.purs"), join(workspace, "src/Main.purs"));
// Snapshot library sources too: concurrent work in a sibling must not change
// the FFI after the frontend or during backend cache publication.
const packages = join(workspace, "packages");
mkdirSync(packages);
const snapshots = [];
function snapshot(source) {
  const target = join(packages, basename(source));
  mkdirSync(target);
  cpSync(join(source, "src"), join(target, "src"), { recursive: true });
  writeFileSync(join(target, "spago.yaml"), readFileSync(join(source, "spago.yaml")));
  for (const file of ["go-dependencies.json"]) {
    if (existsSync(join(source, file))) copyFileSync(join(source, file), join(target, file));
  }
  snapshots.push(target);
  return target;
}
const overrides = readFileSync(join(root, "spago.yaml"), "utf8").split("  extraPackages:\n")[1]
  .replace(/path: "([^"]+)"/g, (_, path) => `path: ${JSON.stringify(snapshot(resolve(root, path)))}`);
const sqliteSnapshot = snapshot(root);
writeFileSync(join(workspace, "spago.yaml"), `package:
  name: sqlite3-integration
  dependencies: [sqlite3, aff, arrays, assert, avar, console, effect, either, exceptions, foreign, maybe, prelude, transformers]
workspace:
  packageSet:
    registry: 77.7.0
  extraPackages:
${overrides}    sqlite3:
      path: ${JSON.stringify(sqliteSnapshot)}
`);
const env = { ...process.env,
  PATH: [join(workspace, "typed-bin"), join(compiler, "node_modules/.bin"), process.env.PATH].join(delimiter),
  GOWORK: "off", GOPURS_JS: "1", GOPURS_RUST: "0", GOPURS_DAEMON: "0", GOPURS_RESIDENT: "0"
};
function run(label, command, args, cwd = workspace) {
  const result = spawnSync(command, args, { cwd, env, encoding: "utf8", timeout: 300000, maxBuffer: 16 * 1024 * 1024 });
  writeFileSync(join(workspace, `${label}.log`), (result.stdout ?? "") + (result.stderr ?? ""));
  assert.ifError(result.error);
  assert.equal(result.status, 0, `${label}\n${result.stdout}\n${result.stderr}`);
  console.log(`${label}: passed`);
  return result.stdout;
}
run("native-race", "go", ["test", "-race", "-count=1", "./src/Database"], root);
run("frontend", "spago", ["build", "-q", "--offline"]);
const output = join(workspace, "output");
writeFileSync(join(output, "go.mod"), readFileSync(join(root, "go.mod"), "utf8").replace(/^module .*/m, "module gopurs/output"));
copyFileSync(join(root, "go.sum"), join(output, "go.sum"));
run("go-dependencies", "node", [join(compiler, "tools/library-go-dependencies.mjs"), output, ...snapshots]);
for (const mode of ["release", "dev"]) {
  run(`generate-${mode}`, "node", [join(compiler, "bin/gopurs.js"), `--${mode}`, "--main", "Test.Main"]);
  const transcript = run(`execute-${mode}`, "go", ["run", "-mod=readonly", "./main"], output);
  assert.match(transcript, /SQLite PureScript integration passed/);
}
if (process.env.GOPURS_TEST_KEEP_WORKSPACE !== "1") rmSync(workspace, { recursive: true, force: true });
