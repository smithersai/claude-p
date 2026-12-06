import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const pinAndHygiene = CiJob.make("pin-and-hygiene", {
  steps: [
    {
      name: "inspect-zmux-pin",
      run: "grep -nE 'minimum_zig_version|zmux|url|hash' build.zig.zon && node scripts/publish.mjs --check-versions"
    },
    { name: "wiki-check", run: "node .smithers/flows/wiki/sync-wiki.mjs --check" },
    { name: "history-check", run: "node .smithers/flows/mythical-history/generate.mjs --check" },
    {
      name: "factory-and-trust",
      run: "node --test .smithers/tests/factory-projections.test.mjs .smithers/tests/trust-boundaries.test.mjs .smithers/tests/install-checksum.test.mjs"
    }
  ]
})

const zigTestsAndUphill = CiJob.make("zig-tests-and-uphill", {
  needs: ["pin-and-hygiene"],
  steps: [
    {
      name: "zig-build-and-test",
      run: "if command -v zig >/dev/null 2>&1; then zig fmt --check . && zig build -Doptimize=ReleaseSafe && zig build test --summary all; else echo 'zig not installed on runner; skipping zig build/test'; fi",
      timeoutSeconds: 600
    },
    {
      name: "uphill-check",
      run: "if command -v uphill >/dev/null 2>&1; then uphill check; else npx --yes uphill@0.0.11 check; fi",
      timeoutSeconds: 300
    }
  ]
})

export default Flow.make("deps-rebuild", {
  description: "Check claude-p zmux pin and version hygiene, verify wiki/history/factory integrity, run Zig tests, and check Uphill.",
  capabilities: ["sandbox:job"],
  modelInvocable: true,
  payload: {
    run: Schema.String,
    repo: Schema.String,
    sha: Schema.String,
    ref: Schema.String,
    event: Schema.String
  },
  success: Schema.Struct({
    pinAndHygiene: CiJob.Result,
    zigTestsAndUphill: CiJob.Result
  }),
  body: (run) =>
    Node.all({
      pinAndHygiene: pinAndHygiene.call(run),
      zigTestsAndUphill: zigTestsAndUphill.call(run)
    })
})
