import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const promptCheck = CiJob.make("gardening-prompt", {
  steps: [
    {
      name: "verify-prompt",
      run: "test -s .smithers/prompts/gardening.md && head -n 5 .smithers/prompts/gardening.md"
    }
  ]
})

const hygieneAndFactory = CiJob.make("hygiene-and-factory", {
  steps: [
    { name: "version-hygiene", run: "test -s LICENSE && node scripts/publish.mjs --check-versions" },
    {
      name: "js-and-factory-tests",
      run: "node --test .smithers/tests/install-checksum.test.mjs .smithers/tests/factory-projections.test.mjs .smithers/tests/trust-boundaries.test.mjs tests/prop/js_supplychain_prop.mjs"
    },
    { name: "wiki-check", run: "node .smithers/flows/wiki/sync-wiki.mjs --check" },
    { name: "history-check", run: "node .smithers/flows/mythical-history/generate.mjs --check" },
    {
      name: "smthrs-factory-check",
      run: "if command -v smthrs >/dev/null 2>&1; then smthrs target //.smithers:factory-check; else npx --yes --package=@smthrs/cli@1.0.0-rc.23 smthrs target //.smithers:factory-check; fi",
      timeoutSeconds: 300
    }
  ]
})

const zigAndUphill = CiJob.make("zig-and-uphill", {
  needs: ["hygiene-and-factory"],
  steps: [
    {
      name: "zig-fmt-and-tests",
      run: "if command -v zig >/dev/null 2>&1; then zig fmt --check . && zig build test --summary all; else echo 'zig not installed on runner; skipping zig tests'; fi",
      timeoutSeconds: 600
    },
    {
      name: "uphill-check",
      run: "if command -v uphill >/dev/null 2>&1; then uphill check; else npx --yes uphill@0.0.11 check; fi",
      timeoutSeconds: 300
    }
  ]
})

export default Flow.make("gardening", {
  description: "Daily claude-p gardening: verify prompt, version hygiene, factory/wiki/history/trust/JS tests, Zig suites, and Uphill.",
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
    promptCheck: CiJob.Result,
    hygieneAndFactory: CiJob.Result,
    zigAndUphill: CiJob.Result
  }),
  body: (run) =>
    Node.all({
      promptCheck: promptCheck.call(run),
      hygieneAndFactory: hygieneAndFactory.call(run),
      zigAndUphill: zigAndUphill.call(run)
    })
})
