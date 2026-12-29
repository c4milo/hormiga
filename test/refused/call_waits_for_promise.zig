//! Two steps at once, whose calls say that they wait for a promise.
const hormiga = @import("hormiga");
const oruga = @import("oruga");

const Run = hormiga.Run(error{});
const Step = @TypeOf(@as(*Run, undefined).step("step", Call{}));

const Call = struct {
    pub const WaitResult = error{Stopped}!void;
    pub const waits_for_promise = true;

    pub fn wait_poll(_: *Call) ?WaitResult {
        return null;
    }

    pub fn wait_stop(_: *Call) void {}
};

export fn wait_for_all(steps: *[2]Step, promises: *[2]oruga.Promise(Step.WaitResult)) bool {
    var all = oruga.all(steps, promises);
    return all.wait_poll() != null;
}
