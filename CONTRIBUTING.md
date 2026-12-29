# Contributing

Bug reports, questions and pull requests are welcome.

## Before you write code

- **A small fix** needs no issue. Open the pull request.
- **A change of a public name, a limit, what is saved or a dependency** needs an issue first.
- **A security bug** goes through the private route of [SECURITY.md](SECURITY.md), and never through an issue
  or a pull request.

## Check a change

You need Zig 0.16.0 and git. The first build fetches the other tools.

```sh
zig build test
(cd examples/order && zig build test)
```

The first command runs the tests, the lint and the format check. `zig build test -Dtest-filter="crash"` runs
only the tests with that text in their name.

After a change to `src/postgres/` or to what a storage must do, also run the tests that need a server. The script starts
one of its own, and removes it. You need the programs of PostgreSQL 15 or later. If the script does not find them, give
their directory in `HORMIGA_POSTGRES_BIN`:

```sh
test/postgres.sh
test/postgres.sh example
```

After a change to `src/s3/` or to what a storage must do, also run its tests with a MinIO server. This script starts one
of its own too. It takes the `minio` in PATH, or the program that `HORMIGA_MINIO` names:

```sh
test/s3.sh
```

After a change to `src/key.zig`, `src/retry.zig` or `src/memory/`, also run the proofs. They take about two
minutes on Linux, and the first run fetches [sapo](https://github.com/c4milo/sapo) and its checker:

```sh
zig build prove -Dsapo
```

## What a change needs

- **A test that fails without it.** A new kind of step or a new way for a run to end goes into the crash tests
  too, in [test/crash_test.zig](test/crash_test.zig).
- **No I/O, no clock and no allocation after the start** in `src/`. The lint checks the first two.
- **A limit with a name** in [src/limits.zig](src/limits.zig) for each loop and each buffer.
- **Small pieces.** A function scores 15 or less on cognitive complexity, and a file has 500 lines or fewer.
  Split it, and do not raise the limit.

## Commits

- The subject is `type: description` or `type(scope): description`, in 72 columns or fewer, such as
  `fix: keep the lease while a step is saved`.
- The type is `feat`, `fix`, `docs`, `test`, `refactor`, `perf`, `build`, `ci` or `chore`.
- The body says why.
- A message names no AI tool, and it has no `Co-Authored-By` line.
- `zig build hooks` makes git check the messages and run the lint before each push.

## Where things are

| Path | Holds |
| --- | --- |
| [src/engine.zig](src/engine.zig) | What a program makes: a storage, its workflows and the scheduler together |
| [src/scheduler.zig](src/scheduler.zig) | The claim of due workflows, and the turn of each one |
| [src/execution.zig](src/execution.zig) | One workflow in this process: its lease, its writes and its waits |
| [src/run.zig](src/run.zig), [src/step.zig](src/step.zig), [src/step_state.zig](src/step_state.zig), [src/known_step.zig](src/known_step.zig) and [src/progress.zig](src/progress.zig) | The steps of a run |
| [src/key.zig](src/key.zig) and [src/retry.zig](src/retry.zig) | The key of a step, and the wait before a new try |
| `src/*_proofs.zig` | The proofs, for `zig build prove -Dsapo` |
| [src/storage.zig](src/storage.zig) and [src/storage_port.zig](src/storage_port.zig) | What a storage must do, and how the engine calls it |
| [src/memory/](src/memory) | The storage in memory |
| [src/postgres/](src/postgres) | The storage in PostgreSQL. Its SQL is in `sql/` |
| [src/s3/](src/s3) | The storage in S3 |
| [test/](test) | The tests with whole workflows, and the crashes. `refused/` has the programs that must not compile |
| [examples/order/](examples/order) | A whole program, which the README shows |
| [build/](build) and [tools/](tools) | The steps of the build, the linters, and the install script of CI |
