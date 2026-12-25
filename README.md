# Hormiga

[![CI](https://github.com/c4milo/hormiga/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/c4milo/hormiga/actions/workflows/ci.yml?query=branch%3Amain)
[![Zig 0.16.0](https://img.shields.io/badge/zig-0.16.0-f7a41d.svg)](https://ziglang.org/download/)
[![License: Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)

Hormiga is a Zig library for jobs that must finish, even when the program crashes in the middle. You write
the job as one function and give each step a name:

```zig
pub fn ship_order(shop: *Shop, run: *Run, order: Order) Error!Receipt {
    const cents = try await(run.step("find the price", shop.find_price(run, order.books)));
    _ = try await(run.step("charge the card", shop.charge(run, cents)));
    _ = try await(run.step("send the parcel", shop.send(run, order.customer)));
    return .{ .cents = cents };
}
```

Hormiga saves the result of each step. If the program crashes, another process runs the function again from
the top. Steps that already finished return their saved results without doing the work twice, so the job
continues where it stopped. This technique is called *durable execution*.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/how-it-works-dark.png">
  <img src="docs/how-it-works-light.png" width="760" alt="The first process finds the price, saves it, and crashes while it charges the card. The second process runs the function from the top. It reads the saved price, charges the card with the same key, and sends the parcel. Each result is saved.">
</picture>

> [!WARNING]
> Hormiga is new and not ready for production. It keeps jobs in PostgreSQL, or in memory for tests. Until version
> 1.0, names and the saved format can change.

**Contents:** [Why](#why-you-might-need-it) · [Try it](#try-it) · [Concepts](#concepts) ·
[Guarantees](#what-hormiga-guarantees) · [Install](#install) · [Write a workflow](#write-a-workflow) ·
[Rules](#rules-for-a-workflow) · [Run it](#run-it) · [PostgreSQL](#keep-workflows-in-postgresql) · [Limits](#limits) ·
[Storages](#write-a-storage) ·
[Testing](#how-it-is-tested) · [Status](#status)

## Why you might need it

An order needs a price, a payment and a parcel, and each one is a call to another service. Your program can
stop between any two of those calls: it crashes, its host fails, or you deploy a new version. The customer has
then paid for a parcel that nobody sends.

The usual fix is a status column, a query that finds unfinished orders, and a loop that picks the next call.
It works, but every kind of job needs its own copy, and the order of the steps is scattered over all of them.

With Hormiga:

- **The job reads from top to bottom.** Loops, `if` and `catch` work between steps as they do in any function.
- **Unfinished work is found for you.** Every process looks for jobs that are due, including the ones that a
  crashed process left behind.
- **Failed calls are tried again.** The wait between tries grows. Hormiga never gives up, and tells you when a
  job is stuck.
- **There is no extra server.** Hormiga runs inside your program and keeps its jobs in a storage that you choose.
- **It fits your event loop.** It opens no socket, starts no thread and reads no clock. It allocates memory only
  when it starts.

Choose something else when:

- **The job is one database transaction.** The database already does all of it or nothing.
- **You need several languages or a hosted service.** Look at [Temporal](https://temporal.io) or
  [Restate](https://restate.dev).
- **You need something stable today.** See [Status](#status).

## Try it

You need git and Zig 0.16.0. The [example](examples/order) ships an order with the function above. It crashes
on purpose while it waits for the bank, and then runs a second program:

```sh
git clone https://github.com/c4milo/hormiga
cd hormiga/examples/order
zig build run
```

It prints:

```text
The first program
ask for the price of 3 books
  saved "find the price"
ask the bank for 3600 cents, key ship order/0195d2c8-7a10-7c3e-9b1f-3f6a52d0c001/charge the card
It crashes before the bank answers.

The second program, after the lease has ended
ask the bank for 3600 cents, key ship order/0195d2c8-7a10-7c3e-9b1f-3f6a52d0c001/charge the card
  saved "charge the card"
ask the post to send the parcel to Ada
  "send the parcel" got NoAnswer, and is tried again later
ask the post to send the parcel to Ada
  saved "send the parcel"

The saved result: {"cents":3600}
```

Two things to notice:

- The second program does not ask for the price again. It reads the saved one.
- The bank gets the same key twice. A bank that supports such keys sees one payment, not two.

This example keeps its workflows in memory, and only plays the crash. To see a program end for real, run the same
workflow [with PostgreSQL](#keep-workflows-in-postgresql).

## Concepts

| Term | Meaning |
| --- | --- |
| Workflow | A job, written as one function. It has a kind, such as `ship order`, and a version |
| Step | A named part of a workflow. Hormiga saves its result |
| Run | One pass of a process through the function. A workflow that crashes or waits takes several |
| Storage | Where workflows and results are saved |
| Engine | The part in your program that finds workflows and runs them |
| Lease | The right of one process to run a workflow. It lasts 30 seconds, and the process renews it while it works |

## What Hormiga guarantees

- **A saved result never changes.** Every later run of the workflow reads the same one.
- **The work of a step happens at least once, and not exactly once.** A process can crash after the bank took
  the money and before the result was saved. The step then runs again, so
  [each step must be safe to repeat](#rules-for-a-workflow).
- **Two processes cannot both save.** If a process loses its lease, the storage refuses its writes.

No library can promise "exactly once" for a call to another service, because it cannot see what happened to a
call whose answer was lost.

## Install

The `await` in a workflow comes from [Oruga](https://github.com/c4milo/oruga). Zig 0.16 has no `await` of its
own, so Oruga translates your workflows into code that can pause while it waits. Add both:

```sh
zig fetch --save git+https://github.com/c4milo/hormiga
zig fetch --save git+https://github.com/c4milo/oruga
```

Then connect them in `build.zig`. Here `orders.zig` holds the workflows, and `shop.zig` the code that they call:

```zig
const oruga_build = @import("oruga");

const hormiga = b.dependency("hormiga", .{ .target = target, .optimize = optimize }).module("hormiga");
// Oruga runs while you build, so it takes the machine that builds.
const oruga = b.dependency("oruga", .{ .target = b.graph.host });

const shop = b.createModule(.{ .root_source_file = b.path("src/shop.zig") });
shop.addImport("hormiga", hormiga);
const orders = b.createModule(.{ .root_source_file = oruga_build.generate(b, oruga, b.path("src/orders.zig")) });
orders.addImport("oruga", oruga.module("oruga"));
orders.addImport("shop", shop);

exe.root_module.addImport("hormiga", hormiga);
exe.root_module.addImport("orders", orders);
exe.root_module.addImport("shop", shop);
```

The example's [build.zig](examples/order/build.zig) is a whole file that you can copy.

## Write a workflow

### 1. Name the errors that are final

A declined card is an answer. A lost connection is not. List the final errors, and Hormiga treats every other
one as "no answer yet":

```zig
const Run = hormiga.Run(error{CardDeclined});
```

| A step returns | Hormiga |
| --- | --- |
| A value | Saves it and goes on |
| An error that you listed, such as `error.CardDeclined` | Saves it and gives it to your function, which can handle it or end with it |
| `error.NotReady` | Tries again later. It does not count as a failure, so use it to wait for something slow |
| Any other error | Tries again later, and counts one failed try |

### 2. Write the calls

A step takes something to wait for: a value with a `wait_poll` that returns `null` until the answer is there.
A function that Oruga translates is one too. This one
sends a payment:

```zig
const Charge = struct {
    bank: *Bank,
    run: *Run,
    cents: u32,
    is_sent: bool = false,

    pub const WaitResult = error{ CardDeclined, NoAnswer }!u32;

    pub fn wait_poll(charge: *Charge) ?WaitResult {
        if (charge.is_sent) return charge.bank.answer();
        charge.is_sent = true;
        // The key is the same each time that this step runs, so the bank takes the money once.
        charge.bank.send(charge.cents, charge.run.key());
        return null;
    }

    /// Hormiga calls this when the program stops before the answer.
    pub fn wait_stop(charge: *Charge) void {
        charge.bank.cancel();
    }
};
```

### 3. Handle a final error

To undo earlier work, add a step where you catch the error:

```zig
_ = await(run.step("charge the card", shop.charge(run, cents))) catch |err| {
    if (err != error.CardDeclined) return err;
    _ = try await(run.step("release the books", shop.release(run, order.books)));
    return err;
};
```

Pass on every error that you did not list, as the second line does. Hormiga uses them to pause the function.

### Steps in a loop

Two steps of one workflow cannot share a name: Hormiga pauses the workflow and reports `StepNameUsedTwice`. In a loop, give each step an ID as well:

```zig
// `order.parcels` is a `[3]hormiga.Uuid`.
for (order.parcels) |parcel| {
    _ = try await(run.step_for("send a parcel", parcel, shop.send_parcel(run, parcel)));
}
```

A name has 1 to 64 bytes and no slash. PostgreSQL also needs it to be UTF-8 text without a zero byte. A step cannot
start inside another step.

### What an input or a result can be

Hormiga saves both as JSON, from normal Zig types: booleans, enums, optionals, structs, arrays of a fixed length,
strings as `[]const u8`, and integers of up to 64 bits. It takes no floats, no unions and no other slices, and the
build stops with a message at one of them. A step can also return `void`.

## Rules for a workflow

Hormiga runs your function more than once, which asks five things of it:

1. **Make each step safe to repeat.** Send `run.key()` to services that take an
   [idempotency key](https://docs.stripe.com/api/idempotent_requests): a text that tells the service that two
   requests are the same one. For your own database, use a write that changes nothing the second time.
2. **Decide only from the input and from saved results.** Read the time or make a random number inside a step.
   Otherwise the next run can take another path than the first.
3. **Do not undo work in `defer` or `errdefer`.** They also run when the program stops, and a stop must not undo
   anything.
4. **Do not return a secret from a step, or put one in the input.** Both are saved as readable JSON.
5. **Give a changed workflow a new version.** Register the old function beside the new one until no workflow of
   the old version is left.

One change needs no new version: a new field with a default value in an input or a result. While you deploy, a
process with the old code can meet the new field. It leaves the workflow, and tries it again until a new process
takes it.

## Run it

An engine runs your workflows on your event loop:

```zig
const ShipOrder = hormiga.Workflow("ship order", 1, orders.ship_order);
const Engine = hormiga.Engine(hormiga.Memory, &.{ShipOrder});

var storage: hormiga.Memory = try .init(gpa, .{ .workflows_max = 1_000, .steps_max = 10_000 });
var engine = try Engine.init(gpa, .{
    .context = &shop, // The first argument of each workflow.
    .storage = &storage,
    .seed = seed, // A random number, different in each process.
    .features = .detect(),
    .observe = Shop.observe,
});

// Saves the workflow. The same kind and ID again changes nothing, so a repeated request is safe.
_ = try await(engine.start(ShipOrder, order_id, .{ .customer = "Ada", .books = 3 }, now_ms));

// In each round of your loop. Poll again when an answer arrives, and at `next_ms` at the latest.
const next_ms = engine.poll(now_ms);
```

The memory storage loses its workflows when the program ends, so use it for tests.

### Watch it

`observe` hears what happens. Turn these events into log lines, metrics and alerts:

| Event | What it tells you |
| --- | --- |
| `taken`, `step_done`, `step_refused`, `done`, `refused` | Normal progress. `refused` means that the workflow ended with a final error |
| `waits` | A try gave no answer. The event has the error, the number of tries and the next wait |
| `stuck` | **Alert on this.** Too many tries, or too much time, without a finished step |
| `abandoned` | **Alert on this.** No running program takes the workflow. Often its kind or version is no longer registered |
| `lost` | Another process took the workflow, because this one renewed its lease too late |
| `storage_failed` | A storage call failed. Hormiga tries again by itself |

[event.zig](src/event.zig) lists every field.

### Stop it

Call `engine.stop()`, then poll until `engine.is_idle()`. Other processes can then take the workflows at once.
If your program ends without this, they wait until the lease ends.

### Keep the clocks close

Leases end at a point in time, so the clocks of your hosts should agree to within a few seconds. A wrong clock
can make two processes work on one workflow. The storage still accepts the results of only one.

## Keep workflows in PostgreSQL

The module `hormiga_postgres` keeps workflows in PostgreSQL 15 or later, through
[trompa](https://github.com/c4milo/trompa). Its queries run on your event loop, a
[rotor](https://github.com/c4milo/rotor) loop, and block no thread. Ask for it in `build.zig`:

```zig
const hormiga = b.dependency("hormiga", .{ .target = target, .optimize = optimize, .postgres = true });
for ([_][]const u8{ "hormiga", "hormiga_postgres", "trompa", "trompa_rotor", "rotor" }) |name|
    exe.root_module.addImport(name, hormiga.module(name));
```

If your program has a trompa of its own, call `use_trompa` of Hormiga's `build.zig`, so that both use the same one.

Then give the engine this storage:

```zig
const Client = trompa_rotor.Client(.{ .statements = &hormiga_postgres.statements });
const Queries = hormiga_postgres.Queries(Client);
const Storage = hormiga_postgres.Storage(Client, Queries);
const Engine = hormiga.Engine(Storage, &.{ShipOrder});

// Makes the tables, or brings them up to date. It does nothing when they are.
if (try hormiga_postgres.Migrations.run(&client, .migrate, .fromSeconds(60)) != .version) return error.MigrationFailed;

var storage: Storage = .{ .client = &client };
```

Each event of the client goes to `Queries.take`, and the engine gets its next poll after that. The whole loop is in
[postgres.zig](examples/order/src/postgres.zig) of the example, which you can run against a server of your own:

```sh
cd examples/order
export DATABASE_URL='postgres://postgres:ant@localhost:5432/postgres?sslmode=disable'
zig build -Dpostgres run-postgres -- crash
zig build -Dpostgres run-postgres
```

The first program ends while the bank works. The second one waits up to 30 seconds for the lease to end, and then
goes on without a new price.

Good to know:

- **The client needs room for each run.** A run can have two queries at once, so give `trompa_rotor.Client` a `requests`
  of at least `2 * runs_max + 2`, plus your own queries. Its default of 64 fits the default 16 runs. A full client
  reports `QueueFull`, and the workflow then waits until its lease ends.
- **The tables** are `durable_workflows`, `durable_steps` and `hormiga_versions`, in the first schema of the search path.
  With a migration tool of your own, run the SQL of `hormiga_postgres.schema_versions` in its place.
- **A failed call** reaches `observe` as `storage_failed`. `DatabaseUnavailable` goes away with time, such as during a
  restart of the server. `DatabaseRefused` needs you: often the tables are missing, or the user may not write to them.
- **A row that a person changed** to something that Hormiga cannot read gives `Malformed`, again after each lease. The event
  does not name the workflow. It is the one whose `fence` grows while its `last_step` stays the same.
- **Several processes** can share the tables. Each one skips a workflow that another one is changing.
- **Ended workflows stay** until you delete them. A look for work does not read them.

## Limits

The numbers are first choices, and no measurement stands behind them yet. All are in
[limits.zig](src/limits.zig).

| Limit | Value |
| --- | --- |
| Wait before a new try | 50 ms at first, doubled each time, up to 30 seconds. A random part, up to half, is taken off |
| Stuck | After 10 failed tries, or 15 minutes without a finished step |
| Lease | 30 seconds |
| Steps in one workflow | 64 |
| One input or one result | 4 KiB of JSON |
| One query to PostgreSQL | 5 seconds, with the wait for a connection. `Storage.timeout` changes it |
| Memory | About 540 KiB for each workflow that runs at the same time, 16 of them by default |

## Write a storage

A storage is a Zig type with seven calls. [storage.zig](src/storage.zig) states what each one must do, and the
build fails with a clear message when one is missing. The [storage in memory](src/memory/memory.zig) is a short
one to start from.

One rule matters most: the *fence*. Each time a process takes a workflow, the storage gives it a number, one
higher than the last. The storage refuses every write that carries an older number. A process that slept past
its lease therefore cannot overwrite the work of the process that came after it.

## How it is tested

`zig build test` runs a workflow with every kind of step, and:

- ends the process at every point where one can end, and the next process at every one of its points too;
- makes each storage call of the workflow fail, before its work and after it;
- lets a process sleep past its lease, and wakes it after another one has gone on;
- lets two processes take turns, with a clock that jumps, in 300 random orders;
- gives the engine a storage that answers late or never.

After each crash and each failure, the saved result must match what the outside services did.

`test/postgres.sh` does all of this again with a real PostgreSQL server. It also holds one process up in the middle of
a write while another one comes, ends connections, and hides the tables.

`zig build prove -Dsapo` goes further for the small rules on which the rest stands. [sapo](https://github.com/c4milo/sapo)
checks these for every input inside a stated bound, and not only for examples:

- two different steps never get the same key, and a key always fits its buffer;
- the wait before a new try never overflows and never passes 30 seconds;
- in the storage in memory, a write with an old fence changes nothing, and a saved result never changes.

The bounds are at the top of each `src/*_proofs.zig`. How two processes take turns, and
the storage in PostgreSQL, are tested and not proved yet.

## Status

Hormiga works with PostgreSQL and in memory, and has no release yet. Still missing:

- a call that reads the result of a finished workflow;
- the deletion of old workflows;
- a formal model of how processes hand a workflow over.

## Contributing

Bug reports, questions and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) explains how to check a
change and where things are. Please follow the [code of conduct](CODE_OF_CONDUCT.md), and report security bugs in
private, as [SECURITY.md](SECURITY.md) describes.

## The name

*Hormiga* is Spanish for ant. An ant carries its load home one trip at a time, and another takes over where it
stops.

## License

[Apache 2.0](LICENSE)
