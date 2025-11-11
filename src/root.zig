//! A helper library for complex and descriptive JSON parsing.
//!
//! The two main usage methods are:
//!  - direct usage of `expect*` functions.
//!  - `initFromObject` functions via manual implementation or `initFromObjectImpl`.

const std = @import("std");

const json = std.json;
const mem = std.mem;
const testing = std.testing;

const Value = json.Value;
const Object = json.ObjectMap;
const ValueType = std.meta.Tag(json.Value);

pub const TypeError = error{InvalidType};
pub const FieldError = error{MissingField};
pub const FieldTypeError = FieldError || TypeError;

// TODO: Global variables to configure logging errors.

// -- Expect* -- //

// TODO: This function is problematic for the LSP's type resolution.
/// Resolve a value's tag to the union's field type.
fn resolveValueType(comptime E: ValueType) type {
    return @FieldType(Value, @tagName(E));
}

/// If the value is of type E, return the value at E, otherwise error.
pub fn expectType(comptime E: ValueType, value: *const Value) TypeError!*const resolveValueType(E) {
    if (value.* != E) {
        std.log.err("Expected value to be of type " ++ @tagName(E) ++ " but it was an {t}!", .{value.*});
        return TypeError.InvalidType;
    }
    return &@field(value, @tagName(E));
}

/// If the field exists, return a pointer to it's value, otherwise error.
pub fn expectField(object: *const Object, field: []const u8) FieldError!*const Value {
    return object.getPtr(field) orelse {
        std.log.err("Expected field \"{s}\" on JSON object.", .{field});
        return FieldError.MissingField;
    };
}

/// See the documentation for `expectType` and `expectField`.
pub fn expectTypedField(
    comptime E: ValueType,
    object: *const Object,
    field: []const u8,
) FieldTypeError!*const resolveValueType(E) {
    return expectType(E, try expectField(object, field));
}

// -- InitFromObject -- //

/// A function that consumes an optional Object and returns the value if parsed successfully.
pub fn InitFromObjectFn(comptime T: type) type {
    return *const fn (?*const Object) anyerror!?T;
}

/// Some types require more context to allow for their parsing.
pub fn ContextForType(comptime T: type) type {
    const UnionCtx = struct {
        // TODO: We could also add other methods of tagging, not sure verbatim strings.
        tag_name: []const u8,
    };

    return switch (@typeInfo(T)) {
        .@"union" => |u| if (u.tag_type) |_| UnionCtx else void,
        else => void,
    };
}

/// Given a type, returns the corresponding JSON type (if available).
pub fn getValueTypeForType(comptime V: type) ValueType {
    return switch (@typeInfo(V)) {
        // TODO: Clarify bit-width limits.
        .int => .integer,
        .float => .float,
        .@"struct" => .object,
        .pointer => |ptr| switch (@typeInfo(ptr.child)) {
            // NOTE: []u8's will be interpreted as strings
            .int => |int| if (int.bits == 8 and int.signedness == .unsigned) .string else .array,
            else => @compileError("Array child type \"" ++ @typeName(V) ++ "\" is not translatable to a JSON type!"),
        },
        else => @compileError("Type \"" ++ @typeName(V) ++ "\" is not translatable to a JSON type!"),
    };
}

/// Given a value, unpacks it into it's underlying type.
pub fn realizeValue(comptime V: type, value: *const Value) !V {
    const value_type = comptime getValueTypeForType(V);
    const unwrapped = try expectType(value_type, value);

    return switch (value_type) {
        .integer => @intCast(unwrapped.*),
        .float => @floatCast(unwrapped.*),
        .string => unwrapped.*,
        .object => (try V.initFromObject(unwrapped)).?,
        else => @compileError("TODO"),
    };
}

/// Implements `InitFromObject(T)` with the given context.
/// This will allow _some_ types be parsed from an Object.
pub fn initFromObjectImpl(comptime T: type, comptime Ctx: ContextForType(T)) InitFromObjectFn(T) {
    return struct {
        pub fn impl(object_opt: ?*const Object) anyerror!?T {
            const object = object_opt orelse return null;
            var result: T = undefined;

            switch (@typeInfo(T)) {
                .@"struct" => |@"struct"| {
                    inline for (@"struct".fields) |field| {
                        const value_opt = object.getPtr(field.name);
                        if (value_opt) |value| {
                            @field(result, field.name) = try realizeValue(field.type, value);
                        } else if (field.default_value_ptr == null) {
                            std.log.err("Missing value for required field \"" ++ field.name ++ "\"!", .{});
                            return error.MissingField;
                        }
                    }
                },
                .@"union" => |@"union"| {
                    if (@"union".tag_type) |_| blk: {
                        const tag = (try expectTypedField(.string, object, Ctx.tag_name)).*;
                        const value = try expectField(object, tag);

                        inline for (@"union".fields) |field| {
                            if (std.mem.eql(u8, field.name, tag)) {
                                result = @unionInit(T, field.name, try realizeValue(field.type, value));
                                break :blk;
                            }
                        }

                        std.log.err("[FATAL] Tag \"{s}\" wasn't any of the available values!", .{tag});
                        @panic("See stderr.");
                    } else {
                        // NOTE: While this is easy to do, I'm not sure how useful this would be.
                        @compileError("Unable to parse a union from a JSON object!");
                    }
                },
                else => @compileError("TODO"),
            }

            return result;
        }
    }.impl;
}

// -- Test(s) -- //

test {
    const A = struct {
        value: usize,

        pub const initFromObject = initFromObjectImpl(@This(), {});
    };

    const B = struct {
        value: []const u8,

        pub const initFromObject = initFromObjectImpl(@This(), {});
    };

    const S = union(enum) {
        a: A,
        b: B,

        pub const initFromObject = initFromObjectImpl(@This(), .{ .tag_name = "tag" });
    };

    const raw =
        \\{
        \\  "tag": "a",
        \\  "a": {
        \\      "value": 45
        \\  }
        \\}
    ;
    const parsed = try json.parseFromSlice(json.Value, testing.allocator, raw, .{});
    defer parsed.deinit();

    const object = try expectType(.object, &parsed.value);

    const value = try S.initFromObject(object);
    try testing.expect(value != null);
    try testing.expectEqual(S{ .a = .{ .value = 45 } }, value.?);
}
