//! What a customer's order takes, from the price to the parcel. oruga translates this file.
const await = @import("oruga").await;
const shop_module = @import("shop");

const Error = shop_module.Error;
const Run = shop_module.Run;
const Shop = shop_module.Shop;

pub const Order = struct { customer: []const u8, books: u32 };
pub const Receipt = struct { cents: u32 };

pub fn ship_order(shop: *Shop, run: *Run, order: Order) Error!Receipt {
    const cents = try await(run.step("find the price", shop.find_price(run, order.books)));
    _ = try await(run.step("charge the card", shop.charge(run, cents)));
    _ = try await(run.step("send the parcel", shop.send(run, order.customer)));
    return .{ .cents = cents };
}
