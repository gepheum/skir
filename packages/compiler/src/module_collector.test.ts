import { expect } from "buckwheat";
import * as fs from "fs/promises";
import { describe, it } from "mocha";
import * as os from "os";
import * as path from "path";
import { collectEditableModules } from "./module_collector.js";

describe("module_collector", () => {
  it("#collectEditableModules() returns modules sorted by path", async () => {
    const tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), "skir-collect-"));
    try {
      const relativePaths = [
        "west/v2/dd.skir",
        "north/v1/bb.skir",
        "east/v2/aa.skir",
        "south/v1/cc.skir",
        "down/v1/aa.skir",
        "up/v2/bb.skir",
      ];
      for (const rel of relativePaths) {
        const full = path.join(tmpDir, rel);
        await fs.mkdir(path.dirname(full), { recursive: true });
        await fs.writeFile(full, "struct Foo {}\n", "utf-8");
      }

      const modules = await collectEditableModules(tmpDir);
      expect(modules.map((m) => m.modulePath)).toMatch([
        "down/v1/aa.skir",
        "east/v2/aa.skir",
        "north/v1/bb.skir",
        "south/v1/cc.skir",
        "up/v2/bb.skir",
        "west/v2/dd.skir",
      ]);
    } finally {
      await fs.rm(tmpDir, { recursive: true, force: true });
    }
  });
});
