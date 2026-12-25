# Hormiga

[![CI](https://github.com/c4milo/hormiga/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/c4milo/hormiga/actions/workflows/ci.yml?query=branch%3Amain)
[![Zig 0.16.0](https://img.shields.io/badge/zig-0.16.0-f7a41d.svg)](https://ziglang.org/download/)
[![License: Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)

Hormiga lets a Zig program finish a long job even when the program crashes in the middle. You write the
job as one normal function, and give each of its steps a name:

```zig
pub fn ship_order(shop: *Shop, run: *Run, order: Order) Error!Receipt {
    const cents = try await(run.step("find the price", shop.find_price(run, order.books)));
    _ = try await(run.step("charge the card", shop.charge(run, cents)));
    _ = try await(run.step("send the parcel", shop.send(run, order.customer)));
    return .{ .cents = cents };
}
```

Hormiga saves the result of each step. After a crash, another process runs the function again. Each
finished step gives its saved result at once, and the work goes on from the first step that is not
finished. This is called durable execution.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/how-it-works-dark.png">
  <img src="docs/how-it-works-light.png" width="760" alt="The first process finds the price, saves it, and crashes while it charges the card. The second process runs the function from the top. It reads the saved price, charges the card with the same key, and sends the parcel. Each result is saved.">
</picture>

> [!WARNING]
> Hormiga is new. Its only storage today is in memory, for tests and development, and PostgreSQL is
> next. Until 1.0, a minor version can change each name and the saved format.

The name is Spanish for the ant, which carries its load home one trip at a time.

## The problem

Some jobs take many calls to other services. An order needs a price, a payment and a parcel. A program
can stop between any two of them: it crashes, its host fails, or you deploy a new version. Then someone
has paid for a parcel that nobody sends.

The usual answer is a column that says how far each order is, a query that finds the ones in the middle,
and a loop that chooses the next call. Each new kind of job needs its own column, query, loop and rules
for new tries. The order of the steps is then hard to read, because it is in all of these places.

## Why Hormiga

- **The job reads from top to bottom.** Loops, `if` and `catch` work as usual between the steps.
- **It finds unfinished work by itself.** Each process looks for work that is due, and takes over what a
  process that stopped has left.
- **It tries again.** The waits between two tries grow, and the library never gives up. It tells you when a
  job is stuck.
- **It needs no server of its own.** It is a library, and the jobs are in a storage that you choose.
- **It fits your event loop.** It opens no socket, starts no thread and reads no clock. It allocates memory
  only when it starts.

## Try it

You need git and Zig 0.16.0. [examples/order/](examples/order) ships an order with the function above,
and crashes before the bank answers:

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

The second program does not ask for the price again. It asks the bank again with the same key, so the
bank can see that it is the same payment.

## The words

| Word | Meaning |
| --- | --- |
| Workflow | A job, as one function. It has a kind, such as `ship order`, and a version |
| Step | One named part of a workflow. Its result is saved |
| Run | One time that a process goes through the function. A workflow can take several |
| Storage | Where workflows and results are saved |
| Lease | The right to run a workflow, for 30 seconds. A process keeps it while it works |

## Install

Add Hormiga to your `build.zig.zon`:

```sh
zig fetch --save git+https://github.com/c4milo/hormiga
```

Then give its module to your program, in `build.zig`:

```zig
const hormiga = b.dependency("hormiga", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("hormiga", hormiga.module("hormiga"));
```

The `await` in a workflow comes from [oruga](https://github.com/c4milo/oruga), which cuts a function into
pieces so that it can wait on an event loop. Its README says how to add it to your build, and
[the example's build.zig](examples/order/build.zig) has both.

## Write a workflow

First say which errors are an answer:

```zig
const Run = hormiga.Run(error{CardDeclined});
```

The library treats what a step gives in one of four ways:

| The step gives | The library |
| --- | --- |
| A value | Saves it, and goes on |
| An error of `Run`, such as `error.CardDeclined` | Saves this refusal. The function can handle it, or end with it |
| `error.NotReady` | Tries again later. This is no failure |
| Each other error | Tries again later, and counts a try without an answer |

So a function sees only values and refusals. To undo work after a refusal, add a step where you handle it:

```zig
await(run.step("charge the card", shop.charge(run, cents))) catch |err| {
    if (err != error.CardDeclined) return err;
    try await(run.step("release the books", shop.release(run, order.books)));
    return err;
};
```

A step inside a loop needs a name and an ID: `run.step_for("send a parcel", parcel.id, ...)`. A name has 64
bytes or fewer and no slash, and a step cannot start inside another one.

## The rules

1. **Each step must be safe to run twice.** A crash can come after the work and before the save. The step
   then runs again. `run.key()` gives a text that is the same each time, for a service that takes
   [idempotency keys](https://docs.stripe.com/api/idempotent_requests).
2. **Decide only from the input and from saved results.** Read the time, or make a random number, inside a
   step. If not, the next run can go another way than the first.
3. **Do not undo work in a `defer` or an `errdefer`.** Those also run when the program stops, and a stop must
   not undo the work.
4. **Do not save a secret.** Inputs and results are saved as readable JSON.
5. **Give each change of a workflow in the middle a new version.** Keep the old function registered beside
   the new one until none of the old version is left. A new field with a default value is safe without one: a process
   that still has the old function tries such a workflow again later, until a new process takes it.

## Run it

An engine runs your workflows on your event loop:

```zig
const ShipOrder = hormiga.Workflow("ship order", 1, orders.ship_order);
const Engine = hormiga.Engine(hormiga.Memory, &.{ShipOrder});

var engine = try Engine.init(gpa, .{
    .context = &shop, // The first argument of each workflow.
    .storage = &storage,
    .seed = seed, // Another random number in each process.
    .features = .detect(),
    .observe = Shop.observe,
});

// Saves the workflow. The same kind and ID again changes nothing.
_ = try await(engine.start(ShipOrder, order_id, .{ .customer = "Ada", .books = 3 }, now_ms));

// In each round of your loop. It gives the time of the next poll if nothing happens before.
const next_ms = engine.poll(now_ms);
```

- **`observe` hears each event,** such as a finished step, a new try or a stuck workflow. Make a log line, a
  metric or an alert of it. [event.zig](src/event.zig) lists them.
- **Before your program ends, call `engine.stop()`** and poll until `engine.is_idle()`. Another process can
  then go on at once. Without this, it waits until the lease ends.
- **The clocks of your hosts should agree** to within a few seconds, because a lease ends at a time.

## The limits

All of them are in [limits.zig](src/limits.zig). The numbers are first guesses, with no measurement behind
them yet.

| Limit | Value |
| --- | --- |
| The wait before a new try | 50 ms at first, then twice as long each time, up to 30 seconds. Up to half of it is taken off at random |
| A workflow is stuck | After 10 tries without an answer, or 15 minutes without a finished step. You hear it again at each try, or every 15 minutes |
| The lease | 30 seconds |
| Steps of a workflow | 64 |
| An input or a result | 4 KiB, as JSON |
| Memory of the engine | About 540 KiB for each workflow that runs at once. The default is 16 |

## Write a storage

A storage is a Zig type with seven calls. [storage.zig](src/storage.zig) says what must hold for each one,
and the build stops with a message when a call is missing. [memory.zig](src/memory/memory.zig) is a short one
to start from.

The rule that matters most is the fence. Each process that takes a workflow gets a number that is one more
than the last one, and the storage refuses a write with an older number. So a process that slept past its
lease cannot write over the work of the next one.

## What is not there yet

- A storage that survives the end of the process. PostgreSQL is next.
- The delete of old workflows, and a call that reads the result of a workflow.
- A formal model of the lease and the fence. Until then, the tests below are what checks them.

## When to choose something else

- **The job is one database transaction.** The database already does all of it or nothing.
- **You need a service for many languages.** [Temporal](https://temporal.io) is one.
- **You need something stable today.** Names and the saved format can change until 1.0.

## How it is checked

`zig build test` runs one workflow with every kind of step, and:

- ends the process at each point where one can end, and the next process at each of its points too;
- makes each storage call of the workflow fail once, before its work and after it;
- lets a process sleep past its lease, and wakes it when another one has gone on;
- lets two processes take turns with a clock that jumps, in 300 random orders.

Other tests give it a storage that answers late or never.

After each crash and each failure, the saved result and what the outside services did must agree, as if nothing had
happened.

## Contributing

Bug reports and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) says how to check a change and
where things are. Report a security bug in private, as [SECURITY.md](SECURITY.md) describes.

## License

Apache 2.0. See [LICENSE](LICENSE).
