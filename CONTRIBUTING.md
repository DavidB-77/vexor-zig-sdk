# Contributing to vexor-zig-sdk

Thanks for your interest. This is a single-maintainer project. Please open
an issue before starting a large rewrite so we can agree on the direction.

## Pull requests

- Keep pull requests focused and use an imperative title.
- Describe the problem, why the fix works, and how you tested it.
- Format changed Zig files with `zig fmt` and run `zig build test` with
  Zig 0.15.2 before submitting.

Add a host test for changes to SDK behavior. For changes that affect sBPF
output, follow the relevant build and verification steps in
[`TESTING.md`](TESTING.md). Preserve upstream attribution in [`NOTICE`](NOTICE).
