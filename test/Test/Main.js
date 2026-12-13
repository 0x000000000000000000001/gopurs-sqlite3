import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

export const mkTempDir = () => mkdtempSync(join(tmpdir(), "sqlite3-test-"));

export const removeAll = (path) => () => {
  rmSync(path, { recursive: true, force: true });
};
