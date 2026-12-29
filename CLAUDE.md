# hormiga rules

hormiga is a library for durable execution in Zig 0.16. It is a general product: it names no program that
uses it.

## Read before you change behaviour

- `REVIEW.md`, before you review a pull request or ask for a review: who reviews what, and what stops
  a merge.
- `README.md`: the words, the rules for a workflow, and the limits.
- `src/storage.zig`: what each storage must hold. Each guarantee of the library rests on it.

## Non-negotiables

1. **The first save of a step wins, and a result never changes.** Each run reads the saved result back, the
   first one too, so each run sees the same.
2. **A storage refuses an old fence, and a fence never goes back.**
3. **When in doubt, run the step again.** After a storage call that fails, a process does not know what was
   saved. It leaves the workflow until its lease ends, and never guesses. Steps are idempotent, so this is safe.
4. **The library never gives up on a workflow.** It reports a stuck one, and tries again.
5. **No I/O, no thread, no clock.** The caller gives the time and the seed. The lint rules `io` and
   `determinism` check it.
6. **No allocation after `init`.** Each loop and buffer has a limit in `src/limits.zig`.
7. **No rule deletes a saved workflow** before a TLA+ model of it passes.
8. **The core depends on stdx alone.** Each storage that needs more is a module of its own.

## Conventions

- Use stdx before Zig's `std`, for JSON, UUIDs and hashes for example.
- The rules of the engine are not generic. The types of a program and of a storage end at `workflow.zig`,
  `step.zig`, `storage_port.zig` and `engine.zig`.
- A function and a `test` block have a cognitive complexity of 15 or less. Split it, and never raise the limit.
- A hand-written file has 500 lines or fewer.
- Use the standard term. Before you name a thing, look up its term in PostgreSQL, an RFC or the operating
  system: `idle_timeout_ns`, and not `silence_ns`. Make up a word only when no term exists. The lint rule
  `standard-terms` refuses the words that it knows, and a review asks about each new name.
- An error reads as those of common products do: "Unexpected argument: x".
- A name says what the thing is, and does not repeat the module that it is read through.
- The prose of documents and comments is Simplified Technical English: short sentences, the active voice, no metaphor.
- A commit message is a Conventional Commit, with a subject of 72 columns or fewer and a body of 100 words or
  fewer that says why. It names no AI tool.
- Run `zig build prove -Dsapo` too after a change to `src/key.zig`, `src/retry.zig` or `src/memory/`.
- Run `test/postgres.sh` too after a change to `src/postgres/`, `src/storage.zig` or `test/`.
- Run `test/s3.sh` too after a change to `src/s3/`, `src/storage.zig` or `test/`.
- A version of the tables in `src/postgres/sql/` that a release has never changes. A change is a new file.
- Run `zig build test` before each commit, and `zig build test` in `examples/order/` when the public names or
  the README's example change.

## Ask before

- You change a limit, what is saved, or a public name.
- You add a dependency.
- You weaken an assertion or a test.
