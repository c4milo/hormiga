# Security policy

## How to report a vulnerability

Use GitHub's private vulnerability reports: [open a report](https://github.com/c4milo/hormiga/security/advisories/new).
It stays private between you and the maintainer. Do not open a public issue or a pull request for a
vulnerability.

Say which version you use, what an attacker can do, and how to repeat it.

## What to expect

One maintainer runs this project. You get an answer within 7 days. Within 30 days you hear whether the
report is confirmed, is not a vulnerability, or needs more information. Advisories credit the reporter,
unless you decline.

## Supported versions

The latest commit of `main` gets fixes. There is no release yet.

## In scope

The library in `src/`. For example:

- A step that runs again after its result was saved.
- A write that a storage takes from a process that has lost its lease.
- A workflow that gets the input or the result of another one.
- A saved value that makes the library read or write outside its buffers.

## Out of scope

- `test/`, `tools/` and `examples/`, which are not part of the package.
- A step that is not safe to run twice, which is [the first rule](README.md#rules-for-a-workflow).
- A person who can write to your storage. They can change your workflows, as they can change your data.
