# Hormiga

[![CI](https://github.com/c4milo/hormiga/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/c4milo/hormiga/actions/workflows/ci.yml?query=branch%3Amain)
[![Zig 0.16.0](https://img.shields.io/badge/zig-0.16.0-f7a41d.svg)](https://ziglang.org/download/)
[![License: Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)

Hormiga is a Zig library for durable execution. You write a job as one function and give each step a name:

```zig
pub fn ship_order(shop: *Shop, run: *Run, order: Order) Error!Receipt {
    const cents = try await(run.step("find the price", shop.find_price(run, order.books)));
    _ = try await(run.step("charge the card", shop.charge(run, cents)));
    _ = try await(run.step("send the parcel", shop.send(run, order.customer)));
    return .{ .cents = cents };
}
```

Hormiga saves the result of each step. If the program crashes, another process runs the function again from the
top. A step with a saved result returns it and does not run, so the job continues at the first unfinished step.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/how-it-works-dark.png">
  <img src="docs/how-it-works-light.png" width="760" alt="The first process finds the price, saves it, and crashes while it charges the card. The second process runs the function from the top. It reads the saved price, charges the card with the same key, and sends the parcel. Each result is saved.">
</picture>

> [!WARNING]
> Hormiga is new and not ready for production. It keeps jobs in PostgreSQL, in S3, or in memory for tests. Until version
> 1.0, names and the saved format can change.

## When to use it

An order needs a price, a payment and a parcel, and each one is a call to another service. If the program stops
after the payment, the customer has paid for a parcel that nobody sends. The usual fix is a status column and a
loop that finds unfinished orders and picks the next call. Each kind of job then needs its own loop.

Hormiga replaces that loop. Each process looks for jobs that are due, also those that a crashed process left. It
tries a failed call again after a wait that grows, without end, and reports a job that is stuck.

Hormiga is a library, not a server. The engine runs on your event loop. It opens no socket, starts no thread and
reads no clock, and it allocates memory only in `init`.

Do not use it for a job that fits in one database transaction. If you need other languages or a hosted service,
look at [Temporal](https://temporal.io) or [Restate](https://restate.dev).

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

The second program reads the saved price. It asks the bank again, because it cannot know whether the first call
arrived. Both calls have the same key, so a bank that supports idempotency keys takes the money once.

Both programs run in one process here, with a storage in memory. The [PostgreSQL version](#keep-workflows-in-postgresql)
of the example ends the process.

## Concepts

| Term | Meaning |
| --- | --- |
| Workflow | A job, written as one function. It has a kind, such as `ship order`, and a version |
| Step | A named part of a workflow. Hormiga saves its result |
| Run | One pass of a process through the function. A workflow that crashes or waits takes several |
| Storage | Where workflows and results are saved |
| Engine | The part in your program that finds workflows and runs them |
| Lease | The right of one process to run a workflow. It lasts 30 seconds, and the process renews it while it works |

## Guarantees

- A saved result never changes. Each later run reads the same one.
- A step runs at least once. If a process crashes after the bank took the money and before the result was saved,
  the step runs again. [Each step must be safe to repeat](#rules-for-a-workflow).
- A process that lost its lease cannot save. The storage refuses its writes.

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

### 1. Name the terminal errors

A declined card is an answer. It is a *terminal error*: Hormiga saves it and does not try the step again. A lost
connection is no answer. List the terminal errors, and Hormiga treats every other one as "no answer yet":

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

A step takes a value with a `wait_poll` that returns `null` until the answer is there. The call of a function that
Oruga translates is such a value too. This one sends a payment:

```zig
const Charge = struct {
    bank: *Bank,
    run: *Run,
    cents: u32,
    is_sent: bool = false,

    pub const WaitResult = error{ CardDeclined, NoAnswer }!u32;
    /// For steps in parallel: this call does not wait for the result of another call.
    pub const waits_for_promise = false;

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

### 3. Handle a terminal error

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

Two steps of one workflow cannot share a name. If they do, Hormiga pauses the workflow and reports
`StepNameUsedTwice`. In a loop, give each step an ID as well:

```zig
// `order.parcels` is a `[3]hormiga.Uuid`.
for (order.parcels) |parcel| {
    _ = try await(run.step_for("send a parcel", parcel, shop.send_parcel(run, parcel)));
}
```

A name has 1 to 64 bytes and no slash. PostgreSQL and S3 also need it to be UTF-8 text, and PostgreSQL takes no zero
byte. The call of a step cannot start another step or wait for one: the workflow pauses with `StepInsideStep`.

### Run steps in parallel

Several steps of one workflow can run at the same time. Put each one in a function of its own, and wait for all of
those calls with `all` from Oruga. Each call needs an `oruga.Promise`, which keeps its result:

```zig
const oruga = @import("oruga");
const await = oruga.await;

// `all` can end with `error.Deadlock`.
const Error = Run.Error || error{ NoAnswer, Deadlock };

fn send_one(shop: *Shop, run: *Run, parcel: hormiga.Uuid) Error!u32 {
    return try await(run.step_for("send a parcel", parcel, shop.send_parcel(run, parcel)));
}

// In the workflow:
var sent: [3]oruga.Promise(Error!u32) = @splat(.{});
var calls: [3]oruga.Call(send_one) = undefined;
for (&calls, order.parcels) |*call, parcel| call.* = send_one(shop, run, parcel);
try await(oruga.all(&calls, &sent));
const first = try await(&sent[0]);
```

- A function can use the result of another one. Give it the address of the promise that it needs, such as `&sent[0]`,
  and write `try await(promise)` before its step. A copy that you make before the call ends never gets the result.
- If the functions can only wait for each other, `all` ends with `error.Deadlock`, and the workflow pauses.
- In an `all`, a step does not compile if its call waits for a promise, even if an `all` inside that call runs the
  promise. Wait for the promise before the step, and give its result to the call.
- In an `all`, a `defer` or an `errdefer`, the call of a step must declare `waits_for_promise`, as `Charge` above does.
  The functions that Oruga translates have it already.
- At most 16 steps of a workflow run at once, and the others wait for their turn. `concurrent_steps_max` in the options
  of the engine changes the number.
- A terminal error or a failed try does not stop the other steps. A step without an answer is tried again while the
  others run. When no other step runs or waits for its turn, the workflow leaves the process until the first of the next
  tries. Then each step without a result is tried again, also one with a longer wait of its own.
- Wait for an outside service only inside a step. When the workflow leaves the process for the next try of a step, it
  stops a call outside a step, and the next run starts that call again. If such a call takes over a minute, it can also
  keep a run from its next saved step for too long. Then each new run pauses with `StepNotAwaited`.
- If two steps have one name and ID, the first one to start keeps them in every run. The other one never gets the
  result of the first one: the workflow pauses with `StepNameUsedTwice`.
- After an error that pauses the workflow, such as `StepNameUsedTwice`, no more steps start. The workflow pauses when the
  calls of the other steps that it still polls have ended.
- After a crash, a step with a saved result returns it. Each other step runs, even if its call had ended, because its
  result was not saved.
- Each try of a step starts with a copy of its call. Keep the state of a try, such as `is_sent`, in the call itself.
- Call `run.key()` only inside `wait_poll` or `wait_stop` of the call of a step. There Hormiga knows which step asks, and
  anywhere else the program stops with a panic. The text lives as long as the call, so a callback can use it later.
- Use `all` from Oruga and not your own. If you poll steps by hand, poll every step that has started and has not ended
  in each poll of the workflow, and do not move a step after its first poll. Otherwise the workflow pauses with
  `StepNotAwaited` or `StepMoved`. Hormiga cannot stop a call that nothing polls any more, so a late callback could
  still write to its memory.

### What an input or a result can be

Hormiga saves both as JSON, from normal Zig types: booleans, enums, optionals, structs, arrays of a fixed length,
strings as `[]const u8`, and integers of up to 64 bits. It takes no floats, no unions and no other slices, and the
build stops with a message at one of them. A step can also return `void`.

## Rules for a workflow

Hormiga runs your function more than once, so:

1. Make each step safe to repeat. Send `run.key()` to services that take an
   [idempotency key](https://docs.stripe.com/api/idempotent_requests), so that they do the work once. For your own database, use a write that changes nothing the second time.
2. Decide only from the input and from saved results. Read the time or make a random number inside a step.
   Otherwise the next run can take another path than the first. You can decide by which of several steps ended first,
   because each run gives the saved results back in the order in which they were saved. But wait for the other steps too.
   If the workflow goes on or ends without them, it pauses with `StepNotAwaited`.
3. Do not undo work in `defer` or `errdefer`. They also run when the program stops.
4. Do not return a secret from a step, or put one in the input. Both are saved as readable JSON.
5. Give a changed workflow a new version. Register the old function beside the new one until no workflow of
   the old version is left. If you change a function without a new version, do not remove a step that a workflow has
   saved, add a step before it, or change the order of the steps. Otherwise a step can wait for a result that was
   saved after that of a step that the function has not polled. Hormiga does not give it that result, and the workflow
   pauses with `StepNotAwaited` after a minute. If no step waits like this, Hormiga does not notice the change.

A new field with a default value in an input or a result needs no new version. During a deploy, a process with the
old code can find the new field. It then leaves the workflow to a process with the new code.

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

### Read the result

`engine.status` says whether a workflow has ended, and with what. It works in any process, also after a restart:

```zig
// The strings of the result lie in here.
var strings: [hormiga.limits.json_bytes_max]u8 = undefined;
switch (try await(engine.status(ShipOrder, order_id, now_ms, &strings))) {
    .not_found => {}, // Nobody started it.
    .running => {}, // It has not ended.
    .completed => |receipt| show(receipt),
    .failed => |err| explain(err), // One of the errors that you listed.
}
```

If another version of the workflow saved a result of another type, `status` gives `error.SavedValueUnreadable`.

### Watch it

`observe` gets these events. Set an alert on `stuck` and `abandoned`.

| Event | What it tells you |
| --- | --- |
| `claimed`, `step_completed`, `step_failed`, `completed`, `failed` | Normal progress. `step_failed` means that a step ended with a terminal error, which the workflow can handle. `failed` means that the workflow ended with one |
| `retry_scheduled` | A try gave no answer, or an error paused the workflow. The event has the step if there is one, the error, the next wait, and the number of failed tries of that step, or of pauses by an error, since the workflow last finished a step. In a new run, each number goes on from the highest one of the last run |
| `stuck` | A step had too many failed tries, an error paused the workflow too many times, or no step finished for too long |
| `abandoned` | No running program claims the workflow. Often its kind or version is no longer registered |
| `lease_lost` | This process lost its lease, because it renewed it too late. Another process can claim the workflow |
| `storage_failed` | A storage call failed. Hormiga tries again by itself |

[event.zig](src/event.zig) lists every field.

### Stop it

Call `engine.stop()`, then poll until `engine.is_idle()`. Other processes can then claim the workflows at once.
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

A workflow can have two queries at once. Give `trompa_rotor.Client` a `requests` of at least
`2 * concurrent_workflows_max + 2`, plus your own queries. The default of 64 is enough for the default 16 workflows. If
the client is full, the event has the error `QueueFull`, and the workflow waits until its lease ends.

The tables are `hormiga_workflows`, `hormiga_steps` and `hormiga_versions`, in the first schema of the search path.
If you have a migration tool, run the SQL of `hormiga_postgres.schema_versions` with it. Hormiga deletes no workflow
that has ended.

A failed query reaches `observe` as `storage_failed`, with one of these errors:

| Error | Cause |
| --- | --- |
| `DatabaseUnavailable` | The server restarts, is full or did not answer in time. It passes without your help |
| `DatabaseRefused` | The server refused the statement. Often a table is missing, or the user may not write to it |
| `NotOnStandby` | The primary has the write, and no standby confirmed it |
| `Malformed` | A person changed a row to something that Hormiga cannot read. It is the row whose `fence` grows while its `last_step` stays the same |
| `TooManySteps` | A workflow has more saved steps than the engine takes. Give the engine a higher `steps_max`. Find the row as for `Malformed` |

## Keep workflows in S3

The module `hormiga_s3` keeps workflows in a bucket of S3, or of another store that speaks its protocol. It fits a
program with few workflows that has no database, such as a tool or a scheduled job. Its requests go through a client of
[colibri](https://github.com/c4milo/colibri) on your event loop. Ask for it in `build.zig`:

```zig
const hormiga = b.dependency("hormiga", .{ .target = target, .optimize = optimize, .s3 = true });
for ([_][]const u8{ "hormiga", "hormiga_s3", "colibri", "colibri_rotor", "stdx" }) |name|
    exe.root_module.addImport(name, hormiga.module(name));
```

`colibri_rotor` is the event loop that colibri uses. If your program has a colibri of its own, call `use_colibri` of
Hormiga's `build.zig`.

Then give the engine this storage, and make it the handler of the client:

```zig
const Client = colibri.Client(.{ .quic = false, .tcp_connections = 4, .reactor = .attached });
const Storage = hormiga_s3.Storage(Client);
const Engine = hormiga.Engine(Storage, &.{ShipOrder});

const endpoint: colibri.s3.Endpoint = .{
    .host = "my-bucket.s3.us-east-1.amazonaws.com",
    .region = "us-east-1",
    .access_key_id = access_key_id,
    .secret_access_key = secret_access_key,
    .crypto = crypto,
};
// The storage must not move after this, because the client points to it.
var storage: Storage = try .init(gpa, .{ .client = &client, .endpoint = endpoint, .seed = seed });
try client.init(&.{
    .loop = reactor.shared(),
    .group = group,
    .destination = .{ .addresses = &addresses, .port = 443 },
    .pool = .{
        .cpu_features = crypto.features,
        .authority = endpoint.host, // The signature of each request holds it.
        .protocols = .{ .h3 = false },
        .tls = .{ .trust = .{ .web_pki = .{ .anchors = &anchors, .server_name = endpoint.host } }, .crypto = crypto },
        .timeouts = .{ .read_ns = 10 * std.time.ns_per_s }, // Without it, a lost answer can hold a call for ever.
    },
    .unix_seconds = now_ms / 1_000,
}, &storage);
```

Poll the engine after each tick of the reactor. `reactor` and `group` come from `colibri_rotor`, and `crypto` from `stdx`.
`addresses` holds the addresses of the host, which your program looks up, and `anchors` the root certificates that it
trusts. [s3_program.zig](test/s3_program.zig) shows how the tests make the reactor and the client, without TLS.

The bucket must be there. The access key needs `s3:GetObject`, `s3:PutObject` and `s3:DeleteObject` on the objects, and
`s3:ListBucket` on the bucket. The seed must be random, and different in each process and at each start: two processes
with one seed could both claim a workflow. Use TLS, because the signature of a request does not cover the content of a
write. S3 refuses a request whose time is 15 minutes off.

The engine reads the unfinished workflows one after the other, so keep to a few hundred of them. You pay for each
request. An idle engine polls the storage once a second by default, and each poll lists the unfinished workflows. A
longer `storage_poll_interval_ms` in the options of the engine sends fewer requests, but a workflow that another process
started then waits longer.

[docs/s3.md](docs/s3.md) has the objects, the costs, lifecycle rules, the errors and what another store must do. No test
has used Amazon's own S3 yet, only a simulated store and MinIO.

## Limits

No measurement supports these numbers yet. They are in [limits.zig](src/limits.zig), and those of one storage are in
[postgres/limits.zig](src/postgres/limits.zig) and [s3/limits.zig](src/s3/limits.zig).

| Limit | Value |
| --- | --- |
| Wait before a new try | 50 ms at first, doubled each time, up to 30 seconds. A random part, up to half, is taken off |
| Stuck | After 10 failed tries of one step, 10 pauses by an error, or 15 minutes without a finished step |
| Lease | 30 seconds |
| Steps in one workflow | 64. `steps_max` in the options of the engine changes it. The storage in S3 has an option of the same name, which must be as high or higher. Raise both in every process before a workflow needs it. A workflow that starts more steps pauses with the error `TooManySteps` |
| Steps of one workflow at once | 16. `concurrent_steps_max` in the options of the engine changes it |
| One input or one result | 4 KiB of JSON |
| One query to PostgreSQL | 5 seconds, with the wait for a connection. `Storage.timeout` changes it |
| Poll of the storage by an idle engine | Every second. `storage_poll_interval_ms` in the options of the engine changes it |
| Calls to S3 at once | 8, each with about 640 KiB, and about 9 KiB more for each step over 64 in the `steps_max` of the storage. One more waits. `calls_max` changes it, to 3 or more |
| Memory | About 540 KiB for each workflow that runs at the same time, 16 of them by default. Each step over 64 in `steps_max` adds about 8 KiB to each |

## Write a storage

A storage is a Zig type with eight calls. [storage.zig](src/storage.zig) states what each one must do, and the
build names a call that is missing. The [storage in memory](src/memory/memory.zig) is the shortest example.

Each time a process claims a workflow, the storage gives it a number, one higher than the last. This number is the
*fence*. The storage refuses each write with an older fence, so a process that slept past its lease cannot
overwrite the work of the next one.

## How it is tested

`zig build test` runs a workflow with every kind of step, and:

- ends the process at every point where one can end, and the next process at every one of its points too;
- makes each storage call of the workflow fail, before its work and after it;
- lets a process sleep past its lease, and wakes it after another one has gone on;
- lets two processes take turns, with a clock that jumps, in 300 random orders;
- gives the engine a storage that answers late, and a step that never answers;
- does the first four again with a workflow whose steps run in parallel;
- crashes a workflow that decides by which step ended first, and checks that the next run decides the same.

After each crash and each failure, the saved result must match what the outside services did.

`test/postgres.sh` repeats the crashes, the failed calls, the late process and the two processes with a PostgreSQL
server. It also stops one process in the middle of a write while another one claims a workflow, ends a connection, and
renames a table.

The storage in S3 passes the same crash tests with a simulated store. The store loses, delays and repeats each request in
turn, or answers that it is busy, and checks at each write that no fence goes back and no saved step changes. Two
processes also share it with random faults, in 300 random orders. `test/s3.sh` runs the storage against a
[MinIO](https://github.com/minio/minio) server.

`zig build prove -Dsapo` checks these rules with [sapo](https://github.com/c4milo/sapo), for every input inside a
bound:

- two different steps never get the same key, and a key always fits its buffer;
- the wait before a new try never overflows and never passes 30 seconds;
- in the storage in memory, a write with an old fence changes nothing, and a saved result never changes.

The bounds are at the top of each `src/*_proofs.zig`. No proof covers two processes that take turns, or the storages
in PostgreSQL and in S3.

## Status

Hormiga works with PostgreSQL, with S3 and in memory, and has no release yet. Still missing:

- the deletion of old workflows;
- a formal model of how processes hand a workflow over.

## Contributing

Bug reports, questions and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) explains how to check a
change and where things are. Please follow the [code of conduct](CODE_OF_CONDUCT.md), and report security bugs in
private, as [SECURITY.md](SECURITY.md) describes.

## License

[Apache 2.0](LICENSE)
