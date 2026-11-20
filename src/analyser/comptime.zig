const std = @import("std");
const builtin = @import("builtin");
const Analyser = @import("../analysis.zig");
const ast = @import("../ast.zig");
const offsets = @import("../offsets.zig");
const Ast = std.zig.Ast;
const Type = Analyser.Type;
const Handle = @import("../DocumentStore.zig").Handle;
const Error = Analyser.Error;
const InternPool = @import("InternPool.zig");
const SpecializationKey = @import("specialization_cache.zig").Key;
const FieldIndex = @import("field_index.zig");

pub const Value = struct {
    ty: Type,
    /// Auxiliary lookup only: field names/order remain unchanged when cells
    /// clone or mutate values. This does not participate in semantic identity.
    field_index: ?*const FieldIndex = null,
    data: union(enum) {
        array: []const Type,
        sequence: Sequence,
        fields: []const Field,
        optional: ?Type,
        error_union: ErrorUnion,
        reference: *Reference,
        pointee: Pointee,
        numeric_pointer: u64,
        /// Symbolic integer identity for `@intFromError`. Zig assigns the
        /// concrete integer globally, so ZLS only preserves the source error
        /// value for equality and `@errorFromInt` round trips.
        error_code: Type,
        /// Source-backed value used when an aggregate element cannot be
        /// materialized by the intern pool but can still be copied at comptime.
        expression: Analyser.NodeWithHandle,
    },

    pub const Field = struct { name: []const u8, value: Type };
    pub const Sequence = struct {
        backing: []const Type,
        offset: usize,
        len: usize,
        elements_valid: bool,
        origin: ?Pointee = null,

        fn sameBacking(self: Sequence, other: Sequence, analyser: *Analyser) ?bool {
            if (self.origin) |origin| {
                const other_origin = other.origin orelse return null;
                return origin.eql(other_origin);
            } else if (other.origin != null) return null;
            if (self.backing.ptr == other.backing.ptr) return true;
            for (self.backing) |item| if (!isKnown(item, analyser, 0)) return null;
            for (other.backing) |item| if (!isKnown(item, analyser, 0)) return null;
            if (self.backing.len != other.backing.len) return false;
            for (self.backing, other.backing) |lhs, rhs| if (!lhs.eql(rhs)) return false;
            return true;
        }

        fn sameAddress(self: Sequence, other: Sequence, analyser: *Analyser) ?bool {
            return (self.sameBacking(other, analyser) orelse return null) and self.offset == other.offset;
        }
    };
    pub const ErrorUnion = union(enum) {
        payload: Type,
        failure: Type,
    };
    pub const Cell = @import("value_cell.zig");
    pub const Pointee = struct {
        value: Type,
        source: Analyser.NodeWithHandle,
        container_type: ?Type,
        path: []const Reference.Access,
        is_static: bool,
        root_value: ?Type = null,
        temporary_value: ?Type = null,

        fn hash(self: Pointee, hasher: anytype) void {
            std.hash.autoHash(hasher, self.temporary_value != null);
            if (self.temporary_value) |value| {
                value.hashWithHasher(hasher);
                hashPath(self.path, hasher);
                return;
            }
            std.hash.autoHash(hasher, self.is_static);
            if (!self.is_static) (self.root_value orelse self.value).hashWithHasher(hasher);
            std.hash.autoHash(hasher, self.source.node);
            std.hash.autoHash(hasher, self.source.handle.uri.hash());
            std.hash.autoHash(hasher, self.container_type != null);
            if (self.container_type) |container_type| container_type.hashWithHasher(hasher);
            hashPath(self.path, hasher);
        }

        fn eql(self: Pointee, other: Pointee) bool {
            return self.sameRoot(other) and pathEql(self.path, other.path);
        }

        fn sameRoot(self: Pointee, other: Pointee) bool {
            if ((self.temporary_value == null) != (other.temporary_value == null)) return false;
            if (self.temporary_value) |value| return value.eql(other.temporary_value.?);
            if (!self.source.eql(other.source) or
                self.is_static != other.is_static or
                (self.container_type == null) != (other.container_type == null)) return false;
            if (!self.is_static and !(self.root_value orelse self.value).eql(other.root_value orelse other.value)) return false;
            if (self.container_type) |container_type| {
                if (!container_type.eql(other.container_type.?)) return false;
            }
            return true;
        }
    };
    pub const Reference = struct {
        storage: *Cell,
        path: []const Access,

        pub const Access = union(enum) {
            field: []const u8,
            index: usize,
            tuple_index: usize,
            optional_payload,
            error_union_payload,
        };

        fn hash(self: Reference, hasher: anytype) void {
            std.hash.autoHash(hasher, @intFromPtr(self.storage));
            for (self.path) |access| {
                std.hash.autoHash(hasher, std.meta.activeTag(access));
                switch (access) {
                    .field => |name| hasher.update(name),
                    .index, .tuple_index => |index| std.hash.autoHash(hasher, index),
                    .optional_payload, .error_union_payload => {},
                }
            }
        }

        fn eql(self: Reference, other: Reference) bool {
            if (self.storage != other.storage or self.path.len != other.path.len) return false;
            return pathEql(self.path, other.path);
        }
    };

    pub fn hash(self: *const Value, hasher: anytype) void {
        self.ty.hashWithHasher(hasher);
        std.hash.autoHash(hasher, std.meta.activeTag(self.data));
        switch (self.data) {
            .array => |items| for (items) |item| item.hashWithHasher(hasher),
            .sequence => |view| {
                for (view.backing) |item| item.hashWithHasher(hasher);
                std.hash.autoHash(hasher, view.offset);
                std.hash.autoHash(hasher, view.len);
                std.hash.autoHash(hasher, view.elements_valid);
                std.hash.autoHash(hasher, view.origin != null);
                if (view.origin) |origin| origin.hash(hasher);
            },
            .fields => |fields| {
                var fields_hash: u64 = 0;
                for (fields) |entry| {
                    var field_hasher: std.hash.Wyhash = .init(0);
                    field_hasher.update(entry.name);
                    entry.value.hashWithHasher(&field_hasher);
                    fields_hash +%= field_hasher.final();
                }
                std.hash.autoHash(hasher, fields.len);
                std.hash.autoHash(hasher, fields_hash);
            },
            .optional => |payload| {
                std.hash.autoHash(hasher, payload != null);
                if (payload) |value| value.hashWithHasher(hasher);
            },
            .error_union => |value| {
                std.hash.autoHash(hasher, std.meta.activeTag(value));
                switch (value) {
                    inline else => |item| item.hashWithHasher(hasher),
                }
            },
            .reference => |reference| reference.hash(hasher),
            .pointee => |pointee| pointee.hash(hasher),
            .numeric_pointer => |numeric_address| std.hash.autoHash(hasher, numeric_address),
            .error_code => |error_value| error_value.hashWithHasher(hasher),
            .expression => |node_handle| {
                std.hash.autoHash(hasher, node_handle.node);
                std.hash.autoHash(hasher, node_handle.handle.uri.hash());
            },
        }
    }

    pub fn eql(self: *const Value, other: *const Value) bool {
        if (!self.ty.eql(other.ty) or std.meta.activeTag(self.data) != std.meta.activeTag(other.data)) return false;
        switch (self.data) {
            .array => |items| {
                if (items.len != other.data.array.len) return false;
                for (items, other.data.array) |a, b| if (!a.eql(b)) return false;
            },
            .sequence => |view| {
                const other_sequence = other.data.sequence;
                if (view.offset != other_sequence.offset or view.len != other_sequence.len or
                    view.elements_valid != other_sequence.elements_valid or
                    (view.origin == null) != (other_sequence.origin == null) or
                    view.backing.len != other_sequence.backing.len) return false;
                if (view.origin) |origin| if (!origin.eql(other_sequence.origin.?)) return false;
                for (view.backing, other_sequence.backing) |a, b| if (!a.eql(b)) return false;
            },
            .fields => |fields| {
                if (fields.len != other.data.fields.len) return false;
                for (fields) |a| {
                    const index = other.fieldIndex(a.name) orelse return false;
                    const b = other.data.fields[index];
                    if (!a.value.eql(b.value)) return false;
                }
            },
            .optional => |payload| {
                if ((payload == null) != (other.data.optional == null)) return false;
                if (payload) |value| if (!value.eql(other.data.optional.?)) return false;
            },
            .error_union => |value| {
                if (std.meta.activeTag(value) != std.meta.activeTag(other.data.error_union)) return false;
                return switch (value) {
                    .payload => |item| item.eql(other.data.error_union.payload),
                    .failure => |item| item.eql(other.data.error_union.failure),
                };
            },
            .reference => |reference| return reference.eql(other.data.reference.*),
            .pointee => |pointee| return pointee.eql(other.data.pointee),
            .numeric_pointer => |numeric_address| return numeric_address == other.data.numeric_pointer,
            .error_code => |error_value| return error_value.eql(other.data.error_code),
            .expression => |node_handle| return node_handle.eql(other.data.expression),
        }
        return true;
    }

    pub fn isKnown(value: Type, analyser: *Analyser, depth: u8) bool {
        if (depth == 128) return false;
        return switch (value.data) {
            .ip_index => |payload| if (payload.index) |index|
                !analyser.ip.isUndefined(index) and !analyser.ip.isUnknown(index)
            else
                false,
            .enum_value, .string_value, .type_info_value => true,
            .comptime_value => |comptime_value| switch (comptime_value.data) {
                .array => |items| for (items) |item| {
                    if (!isKnown(item, analyser, depth + 1)) break false;
                } else true,
                .sequence => |view| for (view.backing) |item| {
                    if (!isKnown(item, analyser, depth + 1)) break false;
                } else true,
                .fields => |fields| for (fields) |entry| {
                    if (!isKnown(entry.value, analyser, depth + 1)) break false;
                } else true,
                .optional => |payload| if (payload) |item| isKnown(item, analyser, depth + 1) else true,
                .error_union => |result| switch (result) {
                    inline else => |item| isKnown(item, analyser, depth + 1),
                },
                .reference, .pointee, .numeric_pointer => true,
                .error_code => |error_value| isKnown(error_value, analyser, depth + 1),
                .expression => false,
            },
            else => value.is_type_val,
        };
    }

    pub fn pointerIdentityEql(analyser: *Analyser, lhs: Type, rhs: Type) ?bool {
        if (lhs.data == .type_info_value and lhs.data.type_info_value.reflected_pointer != null) {
            if (rhs.ipIndex()) |index| if (analyser.ip.isNull(index)) return false;
        }
        if (rhs.data == .type_info_value and rhs.data.type_info_value.reflected_pointer != null) {
            if (lhs.ipIndex()) |index| if (analyser.ip.isNull(index)) return false;
        }
        const left = if (lhs.data == .type_info_value and lhs.data.type_info_value.reflected_pointer != null)
            analyser.materializeReflectedPointer(lhs) catch return null
        else
            lhs;
        const right = if (rhs.data == .type_info_value and rhs.data.type_info_value.reflected_pointer != null)
            analyser.materializeReflectedPointer(rhs) catch return null
        else
            rhs;
        return pointerIdentityEqlDepth(analyser, left orelse return null, right orelse return null, 0);
    }

    pub fn numericPointerOrder(analyser: *Analyser, lhs: Type, rhs: Type) ?std.math.Order {
        const lhs_address = numericPointerAddress(lhs);
        const rhs_address = numericPointerAddress(rhs);
        if (lhs_address != null and rhs_address != null) {
            const lhs_type = lhs.typeOf(analyser) catch return null;
            const rhs_type = rhs.typeOf(analyser) catch return null;
            const lhs_instance = lhs_type.instanceUnchecked(analyser) catch return null;
            if (!lhs_type.eql(rhs_type) or lhs_instance.pointerSize(analyser) != .c) return null;
            return std.math.order(lhs_address.?, rhs_address.?);
        }
        if (lhs_address) |pointer_address| {
            if (!isCPointerValue(analyser, lhs)) return null;
            return std.math.order(pointer_address, integerAddress(analyser, rhs) orelse return null);
        }
        if (rhs_address) |pointer_address| {
            if (!isCPointerValue(analyser, rhs)) return null;
            return std.math.order(integerAddress(analyser, lhs) orelse return null, pointer_address);
        }
        return null;
    }

    fn numericPointerAddress(value: Type) ?u64 {
        if (value.data != .comptime_value or value.data.comptime_value.data != .numeric_pointer) return null;
        return value.data.comptime_value.data.numeric_pointer;
    }

    fn isCPointerValue(analyser: *Analyser, value: Type) bool {
        const value_type = value.typeOf(analyser) catch return false;
        const instance = value_type.instanceUnchecked(analyser) catch return false;
        return instance.pointerSize(analyser) == .c;
    }

    fn integerAddress(analyser: *Analyser, value: Type) ?u64 {
        const index = value.ipIndex() orelse return null;
        const type_index = analyser.ip.typeOf(index);
        const tag = analyser.ip.zigTypeTag(type_index) orelse return null;
        if (tag != .int and tag != .comptime_int) return null;
        const numeric_address = analyser.ip.toInt(index, u64) orelse return null;
        const bits = builtin.target.ptrBitWidth();
        if (bits < 64 and numeric_address >= (@as(u64, 1) << @intCast(bits))) return null;
        return numeric_address;
    }

    fn hasPointerIdentity(value: Type, depth: u8) bool {
        if (depth == 128 or value.data != .comptime_value) return false;
        return switch (value.data.comptime_value.data) {
            .reference, .pointee, .sequence, .numeric_pointer => true,
            .optional => |payload| if (payload) |item| hasPointerIdentity(item, depth + 1) else false,
            else => false,
        };
    }

    fn pointerIdentityEqlDepth(analyser: *Analyser, lhs: Type, rhs: Type, depth: u8) ?bool {
        if (depth == 128) return null;
        const lhs_type = lhs.typeOf(analyser) catch return null;
        const rhs_type = rhs.typeOf(analyser) catch return null;
        if (!lhs_type.hasComparablePointerIdentity(analyser, rhs_type)) return null;
        if (lhs.ipIndex()) |index| {
            if (analyser.ip.isNull(index) and hasPointerIdentity(rhs, depth + 1)) return false;
        }
        if (rhs.ipIndex()) |index| {
            if (analyser.ip.isNull(index) and hasPointerIdentity(lhs, depth + 1)) return false;
        }
        if (lhs.data == .comptime_value and lhs.data.comptime_value.data == .optional) {
            return if (lhs.data.comptime_value.data.optional) |payload|
                pointerIdentityEqlDepth(analyser, payload, rhs, depth + 1)
            else if (hasPointerIdentity(rhs, depth + 1)) false else null;
        }
        if (rhs.data == .comptime_value and rhs.data.comptime_value.data == .optional) {
            return if (rhs.data.comptime_value.data.optional) |payload|
                pointerIdentityEqlDepth(analyser, lhs, payload, depth + 1)
            else if (hasPointerIdentity(lhs, depth + 1)) false else null;
        }
        if (lhs.data != .comptime_value or rhs.data != .comptime_value) return null;
        switch (lhs.data.comptime_value.data) {
            .reference => |lhs_reference| switch (rhs.data.comptime_value.data) {
                .reference => |rhs_reference| return lhs_reference.eql(rhs_reference.*),
                else => {},
            },
            .pointee => |lhs_pointee| switch (rhs.data.comptime_value.data) {
                .pointee => |rhs_pointee| return lhs_pointee.eql(rhs_pointee),
                else => {},
            },
            .numeric_pointer => |lhs_address| switch (rhs.data.comptime_value.data) {
                .numeric_pointer => |rhs_address| return lhs_address == rhs_address,
                else => {},
            },
            else => {},
        }
        if (lhs.data.comptime_value.ty.isManyPointerType(analyser) and
            rhs.data.comptime_value.ty.isManyPointerType(analyser))
        {
            if (sequence(lhs)) |lhs_sequence| {
                if (sequence(rhs)) |rhs_sequence|
                    return lhs_sequence.sameAddress(rhs_sequence, analyser);
            }
        }
        return switch (lhs.data.comptime_value.data) {
            .reference => |lhs_reference| switch (rhs.data.comptime_value.data) {
                .reference => |rhs_reference| lhs_reference.eql(rhs_reference.*),
                else => null,
            },
            .pointee => |lhs_pointee| switch (rhs.data.comptime_value.data) {
                .pointee => |rhs_pointee| lhs_pointee.eql(rhs_pointee),
                .sequence => |rhs_sequence| sequencePointeeEql(rhs_sequence, lhs_pointee),
                else => null,
            },
            .sequence => |lhs_sequence| switch (rhs.data.comptime_value.data) {
                .sequence => |rhs_sequence| lhs_sequence.sameAddress(rhs_sequence, analyser),
                .pointee => |rhs_pointee| sequencePointeeEql(lhs_sequence, rhs_pointee),
                else => null,
            },
            .numeric_pointer => |lhs_address| switch (rhs.data.comptime_value.data) {
                .numeric_pointer => |rhs_address| lhs_address == rhs_address,
                else => null,
            },
            else => null,
        };
    }

    pub fn create(analyser: *Analyser, ty: Type, data: @FieldType(Value, "data")) error{OutOfMemory}!Type {
        const value = try analyser.arena.create(Value);
        value.* = .{ .ty = ty, .data = data };
        if (data == .fields) value.field_index = try FieldIndex.create(analyser.arena, data.fields);
        return .{ .data = .{ .comptime_value = value }, .is_type_val = false };
    }

    /// Like `create`, but reuses a field-name index when the layout is unchanged.
    pub fn createSharingIndex(
        analyser: *Analyser,
        ty: Type,
        data: @FieldType(Value, "data"),
        field_index: ?*const FieldIndex,
    ) error{OutOfMemory}!Type {
        const value = try analyser.arena.create(Value);
        value.* = .{ .ty = ty, .data = data, .field_index = if (data == .fields) field_index else null };
        if (data == .fields and value.field_index == null)
            value.field_index = try FieldIndex.create(analyser.arena, data.fields);
        return .{ .data = .{ .comptime_value = value }, .is_type_val = false };
    }

    pub fn createExpression(analyser: *Analyser, ty: Type, node_handle: Analyser.NodeWithHandle) error{OutOfMemory}!Type {
        return create(analyser, ty, .{ .expression = node_handle });
    }

    pub fn deref(value: Type) Type {
        if (value.data == .comptime_value) {
            return switch (value.data.comptime_value.data) {
                .reference => |reference| if (reference.path.len == 0) reference.storage.snapshot() else value,
                .pointee => |pointee| pointee.value,
                else => value,
            };
        }
        return value;
    }

    pub fn elements(value: Type) ?[]const Type {
        const resolved = deref(value);
        if (resolved.data != .comptime_value) return null;
        return switch (resolved.data.comptime_value.data) {
            .array => |items| items,
            .sequence => |view| if (view.elements_valid) view.backing[view.offset..][0..view.len] else null,
            else => null,
        };
    }

    pub fn sequence(value: Type) ?Sequence {
        const resolved = deref(value);
        if (resolved.data != .comptime_value) return null;
        return switch (resolved.data.comptime_value.data) {
            .array => |items| .{ .backing = items, .offset = 0, .len = items.len, .elements_valid = true },
            .sequence => |sequence_value| sequence_value,
            else => null,
        };
    }

    pub fn sequenceAlloc(analyser: *Analyser, value: Type) error{OutOfMemory}!?Sequence {
        if (value.data == .comptime_value and value.data.comptime_value.data == .pointee) {
            const pointee = value.data.comptime_value.data.pointee;
            if (try aggregateElementsAlloc(analyser, pointee.value)) |items| return .{
                .backing = items,
                .offset = 0,
                .len = items.len,
                .elements_valid = true,
                .origin = pointee,
            };
            const root_value = pointee.root_value orelse pointee.temporary_value orelse root: {
                if (!pointee.is_static) return null;
                const declaration: Analyser.DeclWithHandle = .{
                    .decl = .{ .ast_node = pointee.source.node },
                    .handle = pointee.source.handle,
                    .container_type = pointee.container_type,
                };
                break :root declaration.resolveType(analyser) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Canceled => return null,
                } orelse return null;
            };
            if (pointee.path.len == 0) return null;
            const last_access = pointee.path[pointee.path.len - 1];
            const offset = switch (last_access) {
                .index => |index| index,
                else => return null,
            };
            const parent = valueAtPath(analyser, root_value, pointee.path[0 .. pointee.path.len - 1]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return null,
            } orelse return null;
            const items = try aggregateElementsAlloc(analyser, parent) orelse return null;
            if (offset >= items.len) return null;
            var origin = pointee;
            origin.value = parent;
            origin.path = pointee.path[0 .. pointee.path.len - 1];
            return .{
                .backing = items,
                .offset = offset,
                .len = items.len - offset,
                .elements_valid = true,
                .origin = origin,
            };
        }
        if (sequence(value)) |sequence_value| return sequence_value;
        if (value.data == .type_info_value) {
            if (try aggregateElementsAlloc(analyser, value)) |items| return .{
                .backing = items,
                .offset = 0,
                .len = items.len,
                .elements_valid = true,
            };
        }
        return null;
    }

    fn aggregateElementsAlloc(analyser: *Analyser, value: Type) error{OutOfMemory}!?[]const Type {
        if (elements(value)) |items| return items;
        if (value.data == .type_info_value) {
            const collection = value.data.type_info_value.collection orelse return null;
            if (collection.kind != .field_names or collection.index != null or collection.is_optional) return null;
            const len = std.math.cast(usize, collection.len) orelse return null;
            const items = try analyser.arena.alloc(Type, len);
            const old_evaluate_values = analyser.evaluate_comptime_values;
            analyser.evaluate_comptime_values = true;
            defer analyser.evaluate_comptime_values = old_evaluate_values;
            for (items, 0..) |*item, index| {
                const binding = try analyser.resolveBracketAccess(.{ .type = value, .is_const = true }, .{ .single = index }) orelse return null;
                item.* = binding.type;
            }
            return items;
        }
        const payload = switch (value.data) {
            .ip_index => |payload| payload,
            else => return null,
        };
        const value_index = payload.index orelse return null;
        const aggregate = switch (analyser.ip.indexToKey(value_index)) {
            .aggregate => |aggregate| aggregate,
            else => return null,
        };
        const indices = try aggregate.values.dupe(analyser.arena, analyser.ip);
        const result = try analyser.arena.alloc(Type, indices.len);
        for (indices, result) |index, *item| {
            item.* = Type.fromIP(analyser, analyser.ip.typeOf(index), index);
        }
        return result;
    }

    fn valueAtPath(
        analyser: *Analyser,
        root: Type,
        path: []const Reference.Access,
    ) Analyser.Error!?Type {
        var current = root;
        for (path) |access| {
            current = switch (access) {
                .index, .tuple_index => |index| blk: {
                    const items = try aggregateElementsAlloc(analyser, current) orelse return null;
                    if (index >= items.len) return null;
                    break :blk items[index];
                },
                .field => |name| try analyser.resolveFieldAccess(current, name) orelse return null,
                .optional_payload => try analyser.resolveOptionalUnwrap(current) orelse return null,
                .error_union_payload => blk: {
                    const resolved = deref(current);
                    if (resolved.data != .comptime_value or resolved.data.comptime_value.data != .error_union)
                        return null;
                    break :blk switch (resolved.data.comptime_value.data.error_union) {
                        .payload => |payload| payload,
                        .failure => return null,
                    };
                },
            };
        }
        return current;
    }

    pub fn sequenceOffsetDifference(analyser: *Analyser, lhs: Type, rhs: Type) error{OutOfMemory}!?usize {
        const lhs_sequence = try sequenceAlloc(analyser, lhs) orelse return null;
        const rhs_sequence = try sequenceAlloc(analyser, rhs) orelse return null;
        if (!(lhs_sequence.sameBacking(rhs_sequence, analyser) orelse return null)) return null;
        return std.math.sub(usize, lhs_sequence.offset, rhs_sequence.offset) catch null;
    }

    pub fn pointerOffsetDifference(analyser: *Analyser, lhs: Type, rhs: Type) error{OutOfMemory}!?usize {
        if (lhs.data != .comptime_value or rhs.data != .comptime_value) return null;
        if (lhs.data.comptime_value.data == .numeric_pointer and
            rhs.data.comptime_value.data == .numeric_pointer)
        {
            const lhs_info = lhs.data.comptime_value.ty.numericPointerArithmeticInfo(analyser) orelse return null;
            const rhs_info = rhs.data.comptime_value.ty.numericPointerArithmeticInfo(analyser) orelse return null;
            if (!lhs_info.element_type.eql(rhs_info.element_type) or
                lhs_info.element_size == 0 or lhs_info.element_size != rhs_info.element_size) return null;
            const byte_difference = std.math.sub(
                u64,
                lhs.data.comptime_value.data.numeric_pointer,
                rhs.data.comptime_value.data.numeric_pointer,
            ) catch return null;
            if (byte_difference % lhs_info.element_size != 0) return null;
            return std.math.cast(usize, byte_difference / lhs_info.element_size);
        }
        const lhs_pointer = lhs.data.comptime_value.ty.instanceUnchecked(analyser) catch return null;
        const rhs_pointer = rhs.data.comptime_value.ty.instanceUnchecked(analyser) catch return null;
        if (!lhs.data.comptime_value.ty.hasSamePointerElementType(analyser, rhs.data.comptime_value.ty)) return null;
        switch (lhs_pointer.pointerSize(analyser) orelse return null) {
            .one, .many => {},
            .slice, .c => return null,
        }
        switch (rhs_pointer.pointerSize(analyser) orelse return null) {
            .one, .many => {},
            .slice, .c => return null,
        }
        if (try sequenceOffsetDifference(analyser, lhs, rhs)) |difference| return difference;
        return switch (lhs.data.comptime_value.data) {
            .reference => |lhs_reference| switch (rhs.data.comptime_value.data) {
                .reference => |rhs_reference| if (lhs_reference.storage == rhs_reference.storage)
                    pathOffsetDifference(lhs_reference.path, rhs_reference.path)
                else
                    null,
                else => null,
            },
            .pointee => |lhs_pointee| switch (rhs.data.comptime_value.data) {
                .pointee => |rhs_pointee| if (lhs_pointee.sameRoot(rhs_pointee))
                    pathOffsetDifference(lhs_pointee.path, rhs_pointee.path)
                else
                    null,
                .sequence => |rhs_sequence| if (sequencePointeeIndex(rhs_sequence, lhs_pointee)) |lhs_index|
                    std.math.sub(usize, lhs_index, rhs_sequence.offset) catch null
                else
                    null,
                else => null,
            },
            .sequence => |lhs_sequence| switch (rhs.data.comptime_value.data) {
                .pointee => |rhs_pointee| if (sequencePointeeIndex(lhs_sequence, rhs_pointee)) |rhs_index|
                    std.math.sub(usize, lhs_sequence.offset, rhs_index) catch null
                else
                    null,
                else => null,
            },
            else => null,
        };
    }

    fn sequencePointeeEql(sequence_value: Sequence, pointee: Pointee) ?bool {
        const index = sequencePointeeIndex(sequence_value, pointee) orelse return null;
        return sequence_value.offset == index;
    }

    fn sequencePointeeIndex(sequence_value: Sequence, pointee: Pointee) ?usize {
        const origin = sequence_value.origin orelse return null;
        if (!origin.sameRoot(pointee)) return null;
        if (pointee.path.len != origin.path.len + 1 or
            !pathEql(origin.path, pointee.path[0..origin.path.len])) return null;
        return switch (pointee.path[origin.path.len]) {
            .index => |index| index,
            else => null,
        };
    }

    fn optionalTypeEql(lhs: ?Type, rhs: ?Type) bool {
        if ((lhs == null) != (rhs == null)) return false;
        return if (lhs) |lhs_type| lhs_type.eql(rhs.?) else true;
    }

    fn pathEql(lhs: []const Reference.Access, rhs: []const Reference.Access) bool {
        if (lhs.len != rhs.len) return false;
        for (lhs, rhs) |lhs_access, rhs_access| {
            if (std.meta.activeTag(lhs_access) != std.meta.activeTag(rhs_access)) return false;
            switch (lhs_access) {
                .field => |name| if (!std.mem.eql(u8, name, rhs_access.field)) return false,
                .index => |index| if (index != rhs_access.index) return false,
                .tuple_index => |index| if (index != rhs_access.tuple_index) return false,
                .optional_payload, .error_union_payload => {},
            }
        }
        return true;
    }

    fn hashPath(path: []const Reference.Access, hasher: anytype) void {
        for (path) |access| {
            std.hash.autoHash(hasher, std.meta.activeTag(access));
            switch (access) {
                .field => |name| hasher.update(name),
                .index, .tuple_index => |index| std.hash.autoHash(hasher, index),
                .optional_payload, .error_union_payload => {},
            }
        }
    }

    fn pathOffsetDifference(lhs: []const Reference.Access, rhs: []const Reference.Access) ?usize {
        if (lhs.len != rhs.len) return null;
        if (pathEql(lhs, rhs)) return 0;
        if (lhs.len == 0 or !pathEql(lhs[0 .. lhs.len - 1], rhs[0 .. rhs.len - 1])) return null;
        const lhs_index = switch (lhs[lhs.len - 1]) {
            .index => |index| index,
            else => return null,
        };
        const rhs_index = switch (rhs[rhs.len - 1]) {
            .index => |index| index,
            else => return null,
        };
        return std.math.sub(usize, lhs_index, rhs_index) catch null;
    }

    pub fn fieldEntries(value: Type) ?[]const Field {
        const resolved = deref(value);
        if (resolved.data != .comptime_value or resolved.data.comptime_value.data != .fields) return null;
        return resolved.data.comptime_value.data.fields;
    }

    pub fn field(value: Type, name: []const u8) ?Type {
        const resolved = deref(value);
        if (resolved.data != .comptime_value) return null;
        const aggregate = resolved.data.comptime_value;
        const index = aggregate.fieldIndex(name) orelse return null;
        return aggregate.data.fields[index].value;
    }

    pub fn fieldIndex(self: *const Value, name: []const u8) ?usize {
        if (self.data != .fields) return null;
        return FieldIndex.lookup(self.field_index, self.data.fields, name);
    }
};

fn errorSetCastValue(analyser: *Analyser, destination: Type, value: Type) Error!?Type {
    if (!destination.isErrorSetType(analyser)) return null;
    const destination_type = destination.ipIndex() orelse return null;
    const source_type = try value.typeOf(analyser);
    if (!source_type.isErrorSetType(analyser)) return null;

    const value_index = value.ipIndex() orelse return destination.instanceTypeVal(analyser);
    if (analyser.ip.isUndefined(value_index)) return null;
    if (analyser.ip.isUnknown(value_index)) return destination.instanceTypeVal(analyser);
    const error_value = switch (analyser.ip.indexToKey(value_index)) {
        .error_value => |error_value| error_value,
        else => return null,
    };
    if (destination_type != .anyerror_type) {
        const error_set = switch (analyser.ip.indexToKey(destination_type)) {
            .error_set_type => |error_set| error_set,
            else => return null,
        };
        for (0..error_set.names.len) |index| {
            if (error_set.names.at(@intCast(index), analyser.ip) == error_value.error_tag_name) break;
        } else return null;
    }
    const casted = try analyser.ip.get(.{ .error_value = .{
        .ty = destination_type,
        .error_tag_name = error_value.error_tag_name,
    } });
    return Type.fromIP(analyser, destination_type, casted);
}

pub fn resolveIntFromErrorValue(analyser: *Analyser, value: Type) Error!?Type {
    const result_type = Type.fromIP(analyser, .type_type, .u16_type);
    const anyerror_type = Type.fromIP(analyser, .type_type, .anyerror_type);
    const error_value = try errorSetCastValue(analyser, anyerror_type, value) orelse return null;
    const value_index = error_value.ipIndex() orelse return result_type.instanceTypeVal(analyser);
    if (analyser.ip.indexToKey(value_index) != .error_value)
        return result_type.instanceTypeVal(analyser);
    return @as(?Type, try Value.create(analyser, result_type, .{ .error_code = error_value }));
}

pub fn resolveErrorFromIntValue(analyser: *Analyser, value: Type) Error!?Type {
    const anyerror_type = Type.fromIP(analyser, .type_type, .anyerror_type);
    if (value.data == .comptime_value and value.data.comptime_value.data == .error_code) {
        return errorSetCastValue(analyser, anyerror_type, value.data.comptime_value.data.error_code);
    }
    return anyerror_type.instanceTypeVal(analyser);
}

/// A container is identified either by its interned type or by the source
/// declaration that produced a non-interned container type.
const ComptimeContainerKey = union(enum) {
    ip: InternPool.Index,
    scope: Analyser.ScopeWithHandle,

    const Context = struct {
        pub fn hash(_: Context, key: ComptimeContainerKey) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            switch (key) {
                .ip => |index| std.hash.autoHash(&hasher, index),
                .scope => |scope| scope.hashWithHasher(&hasher),
            }
            return hasher.final();
        }

        pub fn eql(_: Context, a: ComptimeContainerKey, b: ComptimeContainerKey) bool {
            return switch (a) {
                .ip => |index| switch (b) {
                    .ip => |other| index == other,
                    .scope => false,
                },
                .scope => |scope| switch (b) {
                    .ip => false,
                    .scope => |other| scope.eql(other),
                },
            };
        }
    };
};

/// A resolved local declaration together with the token that keys its cell,
/// which would otherwise be recomputed on every lookup.
const CellDeclaration = struct {
    decl: Analyser.DeclWithHandle,
    token: Ast.TokenIndex,
};

const CellDeclarationKey = struct {
    handle: *Handle,
    scope: Analyser.Scope.Index,
    name: []const u8,

    const Context = struct {
        pub fn hash(_: Context, key: CellDeclarationKey) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            std.hash.autoHash(&hasher, @intFromPtr(key.handle));
            std.hash.autoHash(&hasher, key.scope);
            hasher.update(key.name);
            return hasher.final();
        }

        pub fn eql(_: Context, a: CellDeclarationKey, b: CellDeclarationKey) bool {
            return a.handle == b.handle and a.scope == b.scope and std.mem.eql(u8, a.name, b.name);
        }
    };
};

pub const Interpreter = struct {
    analyser: *Analyser,
    bindings: Analyser.TokenToTypeMap,
    container_type: ?Type = null,
    runtime_safety: ?bool = null,
    cells: std.array_hash_map.Custom(Analyser.TokenWithHandle, *Value.Cell, Analyser.TokenWithHandle.Context, true) = .empty,
    /// Identifier-to-declaration lookups repeat for every use of a local
    /// variable in a wide generated body. The enclosing scope disambiguates
    /// shadowing, so the result is stable for the interpreter's lifetime.
    cell_declarations: std.HashMapUnmanaged(CellDeclarationKey, ?CellDeclaration, CellDeclarationKey.Context, 80) = .empty,
    /// The last resolved local declaration and its cell. Consecutive
    /// statements resolve the same variable name in the same scope.
    last_cell_decl: ?struct {
        handle: *Handle,
        scope: Analyser.Scope.Index,
        name: []const u8,
        cell: ?*Value.Cell,
    } = null,
    /// Whether a container declares any `comptime` fields. Most wide structs
    /// have none, which lets field writes skip the per-field default lookup.
    container_comptime_fields: std.HashMapUnmanaged(ComptimeContainerKey, bool, ComptimeContainerKey.Context, 80) = .empty,
    last_comptime_fields: ?struct { key: ComptimeContainerKey, value: bool } = null,
    /// Consecutive compound assignments target the same aggregate type.
    last_compound_operand: ?struct { destination: InternPool.Index, operand: ?Type } = null,
    last_vector_operand_check: ?struct { type_index: InternPool.Index, is_vector: bool } = null,
    /// The last compound assignment binary result. Wide bodies repeat the
    /// same operation on the same interned operands in a row.
    last_compound_result: ?struct {
        tag: Ast.Node.Tag,
        lhs: InternPool.Index,
        rhs: InternPool.Index,
        result: Type,
    } = null,
    /// The last generated-field metadata lookup, valid while the maps keep
    /// their sizes.
    last_generated_fields: ?struct {
        type_index: InternPool.Index,
        fields_count: usize,
        indexes_count: usize,
        fields: ?[]const Analyser.GeneratedField,
        field_index: ?*const FieldIndex,
    } = null,
    /// Direct-mapped cache for field-access tokens inside loop bodies, where
    /// the same token resolves again on the next iteration.
    field_token_cache: ?[]FieldTokenCacheEntry = null,
    field_token_cache_shift: u5 = 22,
    /// Direct-mapped cache of identifier node names, so loop bodies do not
    /// re-slice the same variable token on every iteration.
    cell_name_cache: ?[]CellNameCacheEntry = null,
    cell_name_cache_shift: u5 = 22,
    loop_depth: u32 = 0,
    scope_at: ?ScopeAt = null,
    budget: *Budget,
    return_type: ?Type = null,
    interpreting_function: bool = false,
    pending_flow: ?Flow = null,
    break_context: ?*const BreakContext = null,
    /// Populated only while evaluating a call's callee so an implicit method
    /// receiver can be passed without evaluating its source expression twice.
    capture_call_receiver: bool = false,
    pending_call_receiver: ?NodeReceiver = null,

    const ResultLocation = union(enum) {
        none,
        ty: Type,
        reference: ResultReference,
        destructure: []DestructureComponent,

        fn resultType(location: ResultLocation) ?Type {
            return switch (location) {
                .none, .destructure => null,
                .ty => |ty| ty,
                .reference => |reference| reference.ty,
            };
        }
    };
    const ResultReference = struct { target: *Value.Reference, ty: Type };
    const DestructureComponent = union(enum) {
        discard,
        declaration: struct {
            decl: Ast.full.VarDecl,
            ty: ?Type,
            result: ?EvaluatedSource = null,
        },
        reference: ResultReference,

        fn resultType(component: DestructureComponent) ?Type {
            return switch (component) {
                .discard => null,
                .declaration => |decl| decl.ty,
                .reference => |reference| reference.ty,
            };
        }
    };

    const BreakContext = struct {
        parent: ?*const BreakContext,
        label: ?Ast.TokenIndex,
        destination: ResultLocation,
        is_loop: bool,
        preserve_capture_target: bool = false,
        continue_destination: ?Type = null,
        continue_by_ref: bool = false,
    };
    const ContinueResult = struct {
        value: Type,
        reference: ?*Value.Reference = null,
    };
    const default_step_quota = 8192;
    /// Keep editor requests bounded even when source code requests an enormous quota.
    const max_step_quota = 1_000_000;
    const Budget = struct {
        steps: usize = default_step_quota,
        quota: usize = default_step_quota,
        depth: usize = 0,
        expression_depth: usize = 0,
        quota_effects: usize = 0,
        result_pointer_needed: std.AutoHashMapUnmanaged(Analyser.NodeWithHandle, ?bool) = .empty,

        fn raiseQuota(self: *Budget, requested: u32) void {
            // Changing the caller's evaluation quota is an observable effect,
            // including requests already covered by the current quota.
            self.quota_effects +%= 1;
            const new_quota = @min(@as(usize, requested), max_step_quota);
            if (new_quota <= self.quota) return;
            self.steps += new_quota - self.quota;
            self.quota = new_quota;
        }
    };
    const Flow = union(enum) {
        next,
        value: EvaluatedSource,
        returned: EvaluatedSource,
        continued: struct { target: ?Ast.TokenIndex, result: ?ContinueResult },
        stopped: struct { target: ?Ast.TokenIndex, result: ?EvaluatedSource },
        unknown,
    };
    const BranchTarget = union(enum) {
        none,
        node: Ast.Node.Index,
    };
    const OptionalValue = union(enum) {
        absent,
        payload: Type,
    };
    const IntegerValue = union(enum) {
        known: u64,
        unknown,
    };
    const EvaluatedSource = struct {
        value: Type,
        source_node: ?Ast.Node.Index,
        /// Stored out of line: a capture target embeds a pointee snapshot and
        /// would otherwise make every evaluated expression carry it by value.
        capture_target: ?*CaptureTarget = null,
        result_stored: bool = false,
    };

    pub fn needed(handle: *Handle, body: Ast.Node.Index) bool {
        return nodeNeedsEvaluation(&handle.tree, body, body, 0);
    }

    fn isLiteralLeaf(tree: *const Ast, node: Ast.Node.Index) bool {
        return switch (tree.nodeTag(unwrapGroupedSource(tree, node))) {
            .string_literal, .multiline_string_literal, .number_literal, .char_literal, .identifier, .enum_literal => true,
            // An empty struct literal carries no values; checking the node
            // shape avoids building the full struct-init view per element.
            .struct_init_dot_two, .struct_init_dot_two_comma => blk: {
                const nodes = tree.nodeData(node).opt_node_and_opt_node;
                break :blk nodes[0].unwrap() == null and nodes[1].unwrap() == null;
            },
            .struct_init_dot, .struct_init_dot_comma => blk: {
                break :blk tree.extraDataSlice(tree.nodeData(node).extra_range, Ast.Node.Index).len == 0;
            },
            else => false,
        };
    }

    fn allLiteralLeaves(tree: *const Ast, nodes: []const Ast.Node.Index) bool {
        for (nodes) |node| if (!isLiteralLeaf(tree, node)) return false;
        return true;
    }

    fn allLiteralFields(tree: *const Ast, fields: []const Ast.Node.Index) bool {
        for (fields) |field_node| {
            const field = tree.fullContainerField(field_node) orelse return false;
            const value = field.ast.value_expr.unwrap() orelse return false;
            if (!isLiteralLeaf(tree, value)) return false;
        }
        return true;
    }

    /// True when a condition is a method call (possibly negated), which needs
    /// the interpreter's receiver values rather than type-only resolution.
    fn conditionCallsMethod(tree: *const Ast, node: Ast.Node.Index) bool {
        const unwrapped = unwrapGroupedSource(tree, node);
        switch (tree.nodeTag(unwrapped)) {
            .call, .call_comma, .call_one, .call_one_comma => {
                var buffer: [1]Ast.Node.Index = undefined;
                const call_node = tree.fullCall(&buffer, unwrapped).?;
                return tree.nodeTag(unwrapGroupedSource(tree, call_node.ast.fn_expr)) == .field_access;
            },
            .bool_not => return conditionCallsMethod(tree, tree.nodeData(unwrapped).node),
            else => return false,
        }
    }

    fn nodeNeedsEvaluation(tree: *const Ast, node: Ast.Node.Index, body: Ast.Node.Index, depth: u8) bool {
        if (depth == 128) return true;
        if (node != .root and ast.isContainer(tree, node)) {
            var buffer: [2]Ast.Node.Index = undefined;
            const container = tree.fullContainerDecl(&buffer, node) orelse return false;
            for (container.ast.members) |member| {
                const field = tree.fullContainerField(member) orelse continue;
                if (field.comptime_token != null) return true;
            }
            return false;
        }
        switch (tree.nodeTag(node)) {
            .fn_decl, .fn_proto, .fn_proto_one, .fn_proto_simple, .fn_proto_multi => return false,
            .address_of => {
                const operand = unwrapGroupedSource(tree, tree.nodeData(node).node);
                if (ast.isBuiltinCall(tree, operand) and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(operand)), "@as")) return true;
            },
            .@"comptime", .@"try", .@"catch", .@"orelse", .@"errdefer" => return true,
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const name = tree.tokenSlice(tree.nodeMainToken(node));
                if (std.mem.eql(u8, name, "@Union")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = tree.builtinCallParams(&buffer, node).?;
                    // A tagged generated union needs its original enum and
                    // initialized values for tag reflection and conversion.
                    if (params.len == 5 and
                        !(tree.nodeTag(params[1]) == .identifier and
                            (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(params[1])), "null") or
                                std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(params[1])), "undefined")))) return true;
                }
                if ((name.len == "@addrSpaceCast".len and std.mem.eql(u8, name, "@addrSpaceCast")) or
                    std.mem.eql(u8, name, "@alignCast") or
                    std.mem.eql(u8, name, "@atomicLoad") or
                    std.mem.eql(u8, name, "@errorFromInt") or
                    std.mem.eql(u8, name, "@intFromError") or
                    std.mem.eql(u8, name, "@intFromPtr") or
                    std.mem.eql(u8, name, "@ptrCast") or
                    std.mem.eql(u8, name, "@setRuntimeSafety") or
                    std.mem.eql(u8, name, "@ptrFromInt")) return true;
            },
            .array_init_dot, .array_init_dot_comma, .array_init_dot_two, .array_init_dot_two_comma => {
                // Wide literal element lists cannot need evaluation; skip
                // visiting thousands of leaf nodes.
                var buffer: [2]Ast.Node.Index = undefined;
                const init = tree.fullArrayInit(&buffer, node).?;
                if (allLiteralLeaves(tree, init.ast.elements)) return false;
            },
            .struct_init_dot, .struct_init_dot_comma, .struct_init_dot_two, .struct_init_dot_two_comma => {
                var buffer: [2]Ast.Node.Index = undefined;
                const init = tree.fullStructInit(&buffer, node).?;
                if (allLiteralFields(tree, init.ast.fields)) return false;
            },
            .@"if" => {
                const branch = ast.fullIf(tree, node).?;
                if (branch.error_token != null or
                    if (branch.payload_token) |token| tree.tokenTag(token) == .asterisk else false) return true;
                // A condition that calls a method needs the interpreter to
                // supply the receiver's values; plain type resolution would
                // only know the method's type.
                if (conditionCallsMethod(tree, branch.ast.cond_expr)) return true;
            },
            .@"while" => {
                const loop = ast.fullWhile(tree, node).?;
                if (loop.error_token != null or
                    if (loop.payload_token) |token| tree.tokenTag(token) == .asterisk else false) return true;
            },
            .@"for", .for_simple => {
                const loop = ast.fullFor(tree, node).?;
                var token = loop.payload_token;
                for (loop.ast.inputs) |_| {
                    if (tree.tokenTag(token) == .asterisk) return true;
                    token += 2;
                }
            },
            .@"switch", .switch_comma => {
                const switch_node = tree.switchFull(node);
                if (switch_node.label_token != null or switchHasPointerCapture(tree, switch_node)) return true;
            },
            .assign_destructure => {
                for (tree.assignDestructure(node).ast.variables) |lhs| {
                    if (tree.fullVarDecl(lhs) != null) return true;
                }
            },
            else => {},
        }
        if (tree.fullVarDecl(node)) |decl| {
            if (tree.tokenTag(decl.ast.mut_token) == .keyword_var) return true;
            if (decl.ast.init_node.unwrap()) |initializer| {
                // Field reads and method calls need the aggregate's values.
                switch (tree.nodeTag(unwrapGroupedSource(tree, initializer))) {
                    .struct_init,
                    .struct_init_comma,
                    .struct_init_one,
                    .struct_init_one_comma,
                    .struct_init_dot,
                    .struct_init_dot_comma,
                    .struct_init_dot_two,
                    .struct_init_dot_two_comma,
                    => if (hasUseOnReceiver(tree, body, offsets.identifierTokenToNameSlice(tree, decl.ast.mut_token + 1), 0)) return true,
                    else => {},
                }
            }
        }
        var iterator: ast.Iterator = .init(tree, node);
        while (iterator.next(tree)) |child| {
            if (nodeNeedsEvaluation(tree, child, body, depth + 1)) return true;
        }
        return false;
    }

    fn hasUseOnReceiver(tree: *const Ast, node: Ast.Node.Index, name: []const u8, depth: u8) bool {
        if (depth == 128) return false;
        if (node != .root and ast.isContainer(tree, node)) return false;
        switch (tree.nodeTag(node)) {
            .fn_decl, .fn_proto, .fn_proto_one, .fn_proto_simple, .fn_proto_multi => return false,
            .field_access => {
                const receiver = unwrapGroupedSource(tree, tree.nodeData(node).node_and_token[0]);
                if (tree.nodeTag(receiver) == .identifier and
                    std.mem.eql(u8, name, offsets.identifierTokenToNameSlice(tree, tree.nodeMainToken(receiver)))) return true;
            },
            .call, .call_comma, .call_one, .call_one_comma => {
                var buffer: [1]Ast.Node.Index = undefined;
                const call_node = tree.fullCall(&buffer, node).?;
                const callee = unwrapGroupedSource(tree, call_node.ast.fn_expr);
                if (tree.nodeTag(callee) == .field_access) {
                    var receiver = unwrapGroupedSource(tree, tree.nodeData(callee).node_and_token[0]);
                    var remaining: usize = 128;
                    while (remaining != 0) : (remaining -= 1) {
                        receiver = switch (tree.nodeTag(receiver)) {
                            .field_access, .unwrap_optional => unwrapGroupedSource(tree, tree.nodeData(receiver).node_and_token[0]),
                            .array_access => unwrapGroupedSource(tree, tree.nodeData(receiver).node_and_node[0]),
                            .deref => unwrapGroupedSource(tree, tree.nodeData(receiver).node),
                            else => break,
                        };
                    }
                    if (tree.nodeTag(receiver) == .identifier and
                        std.mem.eql(u8, name, offsets.identifierTokenToNameSlice(tree, tree.nodeMainToken(receiver)))) return true;
                }
            },
            else => {},
        }
        var iterator: ast.Iterator = .init(tree, node);
        while (iterator.next(tree)) |child| {
            if (hasUseOnReceiver(tree, child, name, depth + 1)) return true;
        }
        return false;
    }

    pub fn evaluate(analyser: *Analyser, handle: *Handle, body: Ast.Node.Index) Error!?Type {
        var budget: Budget = .{};
        var interpreter: Interpreter = .{
            .analyser = analyser,
            .bindings = if (analyser.generic_bindings) |bindings| try bindings.clone(analyser.arena) else .empty,
            .budget = if (analyser.comptime_interpreter) |parent| parent.budget else &budget,
        };
        return switch (try interpreter.run(handle, body)) {
            .returned => |result| result.value,
            else => null,
        };
    }

    pub fn evaluateCall(analyser: *Analyser, handle: *Handle, node: Ast.Node.Index) Error!?Type {
        var budget: Budget = .{};
        var interpreter: Interpreter = .{
            .analyser = analyser,
            .bindings = if (analyser.generic_bindings) |bindings| try bindings.clone(analyser.arena) else .empty,
            .budget = if (analyser.comptime_interpreter) |parent| parent.budget else &budget,
        };
        return interpreter.callValue(handle, node);
    }

    pub fn evaluateValue(analyser: *Analyser, handle: *Handle, node: Ast.Node.Index) Error!?Type {
        if (analyser.comptime_interpreter) |interpreter|
            return interpreter.evaluateExpression(handle, node);
        var budget: Budget = .{};
        var interpreter: Interpreter = .{
            .analyser = analyser,
            .bindings = if (analyser.generic_bindings) |bindings| try bindings.clone(analyser.arena) else .empty,
            .budget = &budget,
        };
        if (!interpreter.enterExpression()) return null;
        defer interpreter.leaveExpression();
        const old_bindings = analyser.generic_bindings;
        const old_values = analyser.evaluate_comptime_values;
        const old_numbers = analyser.resolve_number_literal_values;
        const old_flow = analyser.evaluate_comptime_control_flow;
        analyser.comptime_interpreter = &interpreter;
        analyser.generic_bindings = &interpreter.bindings;
        analyser.evaluate_comptime_values = true;
        analyser.resolve_number_literal_values = true;
        analyser.evaluate_comptime_control_flow = true;
        defer {
            analyser.comptime_interpreter = null;
            analyser.generic_bindings = old_bindings;
            analyser.evaluate_comptime_values = old_values;
            analyser.resolve_number_literal_values = old_numbers;
            analyser.evaluate_comptime_control_flow = old_flow;
        }
        return interpreter.evaluateExpression(handle, node);
    }

    pub fn evaluateTyped(
        analyser: *Analyser,
        handle: *Handle,
        node: Ast.Node.Index,
        destination: Type,
    ) Error!?Type {
        if (analyser.comptime_interpreter) |interpreter|
            return interpreter.evaluateTypedExpression(handle, node, destination);
        var budget: Budget = .{};
        var interpreter: Interpreter = .{
            .analyser = analyser,
            .bindings = if (analyser.generic_bindings) |bindings| try bindings.clone(analyser.arena) else .empty,
            .budget = &budget,
        };
        if (!interpreter.enterExpression()) return null;
        defer interpreter.leaveExpression();
        const old_bindings = analyser.generic_bindings;
        const old_values = analyser.evaluate_comptime_values;
        const old_numbers = analyser.resolve_number_literal_values;
        const old_flow = analyser.evaluate_comptime_control_flow;
        analyser.comptime_interpreter = &interpreter;
        analyser.generic_bindings = &interpreter.bindings;
        analyser.evaluate_comptime_values = true;
        analyser.resolve_number_literal_values = true;
        analyser.evaluate_comptime_control_flow = true;
        defer {
            analyser.comptime_interpreter = null;
            analyser.generic_bindings = old_bindings;
            analyser.evaluate_comptime_values = old_values;
            analyser.resolve_number_literal_values = old_numbers;
            analyser.evaluate_comptime_control_flow = old_flow;
        }
        return interpreter.evaluateTypedExpression(handle, node, destination);
    }

    pub fn evaluateTypeWithContainer(analyser: *Analyser, handle: *Handle, node: Ast.Node.Index, container_type: Type) Error!?Type {
        var budget: Budget = .{};
        var interpreter: Interpreter = .{
            .analyser = analyser,
            .bindings = if (analyser.generic_bindings) |bindings| try bindings.clone(analyser.arena) else .empty,
            .budget = if (analyser.comptime_interpreter) |parent| parent.budget else &budget,
        };
        return interpreter.evaluateTypedWithContainer(handle, node, Type.fromIP(analyser, .type_type, .type_type), container_type);
    }

    fn evaluateTypedWithContainer(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        destination: Type,
        container_type: ?Type,
    ) Error!?Type {
        const analyser = self.analyser;
        var child: Interpreter = .{
            .analyser = analyser,
            .bindings = try self.bindings.clone(analyser.arena),
            .container_type = container_type orelse self.container_type,
            .budget = self.budget,
        };
        var display_bindings = if (analyser.display_bindings) |bindings|
            try bindings.clone(analyser.arena)
        else
            Analyser.TokenToNodeMap.empty;
        if (container_type) |container| {
            if (container.data == .container) {
                const info = container.data.container;
                for (info.bound_params.keys(), info.bound_params.values()) |key, value| {
                    try child.bindings.put(analyser.arena, key, value);
                }
                for (info.display_params.keys(), info.display_params.values()) |key, value| {
                    try display_bindings.put(analyser.arena, key, value);
                }
            }
        }
        if (!child.enterExpression()) return null;
        defer child.leaveExpression();
        const old_interpreter = analyser.comptime_interpreter;
        const old_bindings = analyser.generic_bindings;
        const old_display_bindings = analyser.display_bindings;
        analyser.comptime_interpreter = &child;
        analyser.generic_bindings = &child.bindings;
        analyser.display_bindings = &display_bindings;
        defer {
            analyser.comptime_interpreter = old_interpreter;
            analyser.generic_bindings = old_bindings;
            analyser.display_bindings = old_display_bindings;
        }
        return child.evaluateTypedExpression(handle, node, destination);
    }

    const StaticPointeeTarget = struct {
        declaration: Analyser.DeclWithHandle,
        path: []const Value.Reference.Access,
    };
    const CaptureTarget = union(enum) {
        reference: *Value.Reference,
        pointee: Value.Pointee,
    };
    const CaptureOperand = struct {
        value: Type,
        target: ?CaptureTarget,
    };

    /// Capture an aggregate used as the base of `@field` without publishing
    /// the whole local value. Only the selected field escapes from `@field`,
    /// so freezing the root here would force a full copy before every later
    /// field write. The local-reference check is deliberately separate from
    /// `referenceForNode`: probing a temporary `@field` through that function
    /// can evaluate its base and name before returning null.
    fn captureFieldBaseOperand(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        depth: u8,
    ) Error!?CaptureOperand {
        if (try self.isLocalReferenceExpression(handle, node, 0)) {
            const reference = try self.referenceForNode(handle, node) orelse return null;
            return .{
                .value = try self.borrowReference(reference) orelse return null,
                .target = .{ .reference = reference },
            };
        }
        return self.captureOperand(handle, node, depth);
    }

    fn captureOperand(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        depth: u8,
    ) Error!?CaptureOperand {
        if (depth == 128) return null;
        const tree = &handle.tree;
        const unwrapped = unwrapGroupedSource(tree, node);
        if (tree.nodeTag(unwrapped) == .@"nosuspend") {
            return self.captureOperand(handle, tree.nodeData(unwrapped).node, depth + 1);
        }
        if (tree.nodeTag(unwrapped) == .@"comptime") {
            const operand = try self.captureOperand(handle, tree.nodeData(unwrapped).node, depth + 1) orelse return null;
            return .{
                .value = operand.value,
                .target = null,
            };
        }
        if (ast.isBuiltinCall(tree, unwrapped) and
            std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(unwrapped)), "@as"))
        {
            var buffer: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&buffer, unwrapped).?;
            if (params.len != 2) return null;
            const destination = try self.eval(handle, params[0]) orelse return null;
            if (!destination.is_type_val) return null;
            const operand = try self.captureOperand(handle, params[1], depth + 1) orelse return null;
            return .{
                .value = try self.coerceAssignmentFromSource(
                    handle,
                    destination,
                    operand.value,
                    params[1],
                    null,
                ) orelse return null,
                .target = null,
            };
        }
        var block_buffer: [2]Ast.Node.Index = undefined;
        if (tree.blockStatements(&block_buffer, unwrapped) != null) {
            if (!self.tick()) return null;
            const result = self.expressionResult(try self.block(handle, unwrapped, .none, true)) orelse return null;
            return .{ .value = result.value, .target = if (result.capture_target) |target| target.* else null };
        }
        if (tree.nodeTag(unwrapped) == .if_simple or tree.nodeTag(unwrapped) == .@"if") {
            return switch (try self.ifTarget(handle, unwrapped) orelse return null) {
                .node => |target| self.captureOperand(handle, target, depth + 1),
                .none => .{
                    .value = Type.fromIP(self.analyser, .void_type, .void_value),
                    .target = null,
                },
            };
        }
        if (tree.nodeTag(unwrapped) == .@"switch" or tree.nodeTag(unwrapped) == .switch_comma) {
            if (tree.switchFull(unwrapped).label_token != null) {
                const result = self.expressionResult(try self.switchLoop(handle, unwrapped, true, .none, true)) orelse return null;
                return .{ .value = result.value, .target = if (result.capture_target) |target| target.* else null };
            }
            const target = try self.switchTarget(handle, unwrapped) orelse return null;
            return self.captureOperand(handle, target, depth + 1);
        }
        if (tree.nodeTag(unwrapped) == .@"for" or tree.nodeTag(unwrapped) == .for_simple) {
            const result = self.expressionResult(try self.forLoop(
                handle,
                tree.fullFor(unwrapped).?,
                true,
                .none,
                true,
            )) orelse return null;
            return .{ .value = result.value, .target = if (result.capture_target) |target| target.* else null };
        }
        if (tree.nodeTag(unwrapped) == .@"while" or tree.nodeTag(unwrapped) == .while_simple or
            tree.nodeTag(unwrapped) == .while_cont)
        {
            const result = self.expressionResult(try self.whileLoop(
                handle,
                ast.fullWhile(tree, unwrapped).?,
                true,
                .none,
                true,
            )) orelse return null;
            return .{ .value = result.value, .target = if (result.capture_target) |target| target.* else null };
        }
        if (tree.nodeTag(unwrapped) == .slice or tree.nodeTag(unwrapped) == .slice_open or
            tree.nodeTag(unwrapped) == .slice_sentinel)
        {
            const slice = tree.fullSlice(unwrapped).?;
            var base_operand = try self.captureOperand(handle, slice.ast.sliced, depth + 1) orelse return null;
            base_operand.target = self.captureTargetOrTemporary(handle, slice.ast.sliced, base_operand);
            const start_value = try self.integerValue(handle, slice.ast.start) orelse return null;
            const end = if (slice.ast.end.unwrap()) |end_node|
                try self.integerValue(handle, end_node) orelse return null
            else
                null;
            const sentinel = if (slice.ast.sentinel.unwrap()) |sentinel_node|
                (try self.eval(handle, sentinel_node) orelse return null).ipIndex() orelse return null
            else
                .none;
            const access: Analyser.BracketAccess = if (end) |end_value|
                .{ .range = .{
                    .bounds = if (start_value == .known and end_value == .known)
                        .{ start_value.known, end_value.known }
                    else
                        null,
                    .sentinel = sentinel,
                } }
            else
                .{ .open = .{
                    .start = switch (start_value) {
                        .known => |known| known,
                        .unknown => null,
                    },
                    .sentinel = sentinel,
                } };
            const value = try self.analyser.resolveBracketAccessType(base_operand.value, access) orelse return null;
            const start = switch (start_value) {
                .known => |known| std.math.cast(usize, known) orelse return null,
                .unknown => return .{ .value = value, .target = null },
            };
            const base_sequence = try Value.sequenceAlloc(self.analyser, base_operand.value) orelse sequence: {
                const origin = if (base_operand.target) |target| switch (target) {
                    .pointee => |pointee| pointee,
                    .reference => break :sequence null,
                } else break :sequence null;
                const pointer = try self.analyser.resolveAddressOf(true, base_operand.value);
                const pointee = try Value.create(
                    self.analyser,
                    try pointer.typeOf(self.analyser),
                    .{ .pointee = origin },
                );
                break :sequence try Value.sequenceAlloc(self.analyser, pointee);
            };
            if (base_sequence) |captured_sequence| {
                const sliced_sequence = try Value.sequenceAlloc(self.analyser, value) orelse return null;
                var sequence = captured_sequence;
                sequence.offset = std.math.add(usize, sequence.offset, start) catch return null;
                sequence.len = sliced_sequence.len;
                if (sequence.origin == null) {
                    sequence.origin = if (base_operand.target) |target| switch (target) {
                        .pointee => |pointee| pointee,
                        .reference => null,
                    } else null;
                }
                return .{
                    .value = try Value.create(
                        self.analyser,
                        try value.typeOf(self.analyser),
                        .{ .sequence = sequence },
                    ),
                    .target = null,
                };
            }
            return .{
                .value = value,
                .target = null,
            };
        }
        if (tree.nodeTag(unwrapped) == .array_access) {
            const base, const index_node = tree.nodeData(unwrapped).node_and_node;
            var base_operand = try self.captureOperand(handle, base, depth + 1) orelse return null;
            base_operand.target = self.captureTargetOrTemporary(handle, base, base_operand);
            const index = try self.integer(handle, index_node) orelse return null;
            if (self.assignmentAggregateLength(try base_operand.value.typeOf(self.analyser)) != null) {
                if (base_operand.target) |target| if (target == .reference) {
                    base_operand.value = try self.readReference(target.reference) orelse return null;
                };
            }
            const value = try self.analyser.resolveBracketAccessType(base_operand.value, .{ .single = index }) orelse return null;
            if (try Value.sequenceAlloc(self.analyser, base_operand.value)) |sequence| {
                if (index >= sequence.len) return null;
                if (sequence.origin) |origin| {
                    const offset = std.math.add(usize, sequence.offset, index) catch return null;
                    return .{
                        .value = value,
                        .target = .{ .pointee = try self.extendPointee(
                            origin,
                            value,
                            try self.aggregateIndexAccess(origin.value, offset),
                        ) },
                    };
                }
            }
            const base_type = try base_operand.value.typeOf(self.analyser);
            const pointer_size = (try base_type.instanceUnchecked(self.analyser)).pointerSize(self.analyser);
            if (pointer_size == .one and base_operand.value.data == .comptime_value and
                base_operand.value.data.comptime_value.data == .reference)
            {
                const reference = base_operand.value.data.comptime_value.data.reference;
                const aggregate = try self.borrowReference(reference) orelse return null;
                return .{
                    .value = value,
                    .target = .{ .reference = try self.extendReference(reference, try self.aggregateIndexAccess(aggregate, index)) },
                };
            }
            if (pointer_size == null) {
                return .{
                    .value = value,
                    .target = if (base_operand.target) |target|
                        try self.extendCaptureTarget(
                            target,
                            value,
                            try self.aggregateIndexAccess(base_operand.value, index),
                        )
                    else
                        null,
                };
            }
            return .{ .value = value, .target = null };
        }
        if (tree.nodeTag(unwrapped) == .field_access) {
            const base, const field_token = tree.nodeData(unwrapped).node_and_token;
            const base_operand = try self.captureOperand(handle, base, depth + 1) orelse return null;
            const field_name = try self.analyser.identifierTokenName(tree, field_token) orelse return null;
            const value = try self.analyser.resolveComptimeFieldValue(base_operand.value, field_name) orelse return null;
            if (base_operand.value.is_type_val) {
                if (value.is_type_val) return .{ .value = value, .target = null };
                const declaration = try base_operand.value.lookupSymbol(self.analyser, field_name) orelse
                    return .{ .value = value, .target = null };
                const pointee = try self.pointeeForTarget(.{ .declaration = declaration, .path = &.{} }, value);
                return .{ .value = value, .target = if (pointee) |origin| .{ .pointee = origin } else null };
            }
            var targeted_base = base_operand;
            targeted_base.target = self.captureTargetOrTemporary(handle, base, base_operand);
            const target = try self.aggregateCaptureTarget(targeted_base);
            if (target == null) return .{ .value = value, .target = null };
            const aggregate = try self.captureAggregateValue(base_operand.value);
            const aggregate_type = try aggregate.typeOf(self.analyser);
            if (!aggregate_type.isStructType(self.analyser) and !aggregate_type.isUnionType()) {
                return .{ .value = value, .target = null };
            }
            return .{
                .value = value,
                .target = try self.extendCaptureTarget(
                    target.?,
                    value,
                    try self.aggregateFieldAccess(base_operand.value, field_name),
                ),
            };
        }
        if (tree.nodeTag(unwrapped) == .unwrap_optional) {
            const base = tree.nodeData(unwrapped).node_and_token[0];
            const base_operand = try self.captureOperand(handle, base, depth + 1) orelse return null;
            const value = try self.analyser.resolveOptionalUnwrap(base_operand.value) orelse return null;
            const target = self.captureTargetOrTemporary(handle, base, base_operand);
            return .{
                .value = value,
                .target = if (target) |capture_target|
                    try self.extendCaptureTarget(capture_target, value, .optional_payload)
                else
                    null,
            };
        }
        if (tree.nodeTag(unwrapped) == .@"orelse") {
            const lhs, const rhs = tree.nodeData(unwrapped).node_and_node;
            const base_result = try self.captureOperand(handle, lhs, depth + 1);
            const base_operand = base_result orelse return null;
            const base_target = self.captureTargetOrTemporary(handle, lhs, base_operand);
            return switch (try self.optionalValue(base_operand.value) orelse return null) {
                .payload => |value| .{
                    .value = value,
                    .target = if (base_target) |target|
                        try self.extendCaptureTarget(target, value, .optional_payload)
                    else
                        null,
                },
                .absent => blk: {
                    const result = try self.captureOperand(handle, rhs, depth + 1);
                    break :blk result;
                },
            };
        }
        if (tree.nodeTag(unwrapped) == .@"try") {
            const base = tree.nodeData(unwrapped).node;
            const base_operand = try self.captureOperand(handle, base, depth + 1) orelse return null;
            const base_target = self.captureTargetOrTemporary(handle, base, base_operand);
            return switch (try self.errorUnionValue(base_operand.value) orelse return null) {
                .payload => |value| .{
                    .value = value,
                    .target = if (base_target) |target|
                        try self.extendCaptureTarget(target, value, .error_union_payload)
                    else
                        null,
                },
                .failure => |failure| {
                    self.pending_flow = .{ .returned = .{ .value = failure, .source_node = null } };
                    return null;
                },
            };
        }
        if (tree.nodeTag(unwrapped) == .@"catch") {
            const lhs, const rhs = tree.nodeData(unwrapped).node_and_node;
            const base_operand = try self.captureOperand(handle, lhs, depth + 1) orelse return null;
            const base_target = self.captureTargetOrTemporary(handle, lhs, base_operand);
            return switch (try self.errorUnionValue(base_operand.value) orelse return null) {
                .payload => |value| .{
                    .value = value,
                    .target = if (base_target) |target|
                        try self.extendCaptureTarget(target, value, .error_union_payload)
                    else
                        null,
                },
                .failure => |failure| blk: {
                    if (self.catchCaptureToken(handle, unwrapped)) |token| try self.bind(handle, token, failure);
                    break :blk self.captureOperand(handle, rhs, depth + 1);
                },
            };
        }
        if (tree.nodeTag(unwrapped) == .deref) {
            const pointer_operand = try self.captureOperand(handle, tree.nodeData(unwrapped).node, depth + 1) orelse return null;
            const value = try self.analyser.resolveDerefType(pointer_operand.value) orelse return null;
            return .{
                .value = value,
                .target = try self.captureTargetFromPointer(pointer_operand.value, value),
            };
        }
        if (ast.isBuiltinCall(tree, unwrapped) and
            std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(unwrapped)), "@field"))
        {
            var buffer: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&buffer, unwrapped).?;
            if (params.len != 2) return null;
            // Evaluate the base before the name. Aggregate lvalues keep that
            // location; pointer lvalues reload the pointer after name effects;
            // temporary pointers keep the pre-name pointer value.
            const base_operand = try self.captureFieldBaseOperand(handle, params[0], depth + 1) orelse return null;
            var targeted_base = base_operand;
            targeted_base.target = self.captureTargetOrTemporary(handle, params[0], base_operand);
            const name_value = try self.eval(handle, params[1]) orelse return null;
            if (name_value.data != .string_value) return null;
            const field_name = name_value.data.string_value.bytes;
            const base_type = try targeted_base.value.typeOf(self.analyser);
            const base_instance = try base_type.instanceUnchecked(self.analyser);
            const current = if (base_instance.pointerSize(self.analyser) != null) blk: {
                const pointer_value = if (targeted_base.target) |target| switch (target) {
                    .reference => try self.borrowReference(target.reference) orelse return null,
                    .pointee => targeted_base.value,
                } else targeted_base.value;
                break :blk pointer_value;
            } else if (stableAggregateCaptureTarget(targeted_base)) |target| switch (target) {
                .reference => try self.borrowReference(target.reference) orelse return null,
                .pointee => |pointee| pointee.value,
            } else targeted_base.value;
            const value = try self.analyser.resolveComptimeFieldValue(current, field_name) orelse return null;
            // Type namespaces are declarations, not assignable aggregate fields.
            if (current.is_type_val) return .{ .value = value, .target = null };
            const aggregate_target = if (base_instance.pointerSize(self.analyser) != null)
                stableAggregateCaptureTarget(.{ .value = current, .target = null })
            else
                stableAggregateCaptureTarget(targeted_base);
            const target = aggregate_target orelse return .{ .value = value, .target = null };
            const aggregate = switch (target) {
                .reference => try self.borrowReference(target.reference) orelse current,
                .pointee => |pointee| pointee.value,
            };
            const extended = try self.extendCaptureTarget(
                target,
                value,
                try self.aggregateFieldAccess(aggregate, field_name),
            );
            if (extended == .reference) extended.reference.storage.freezePath(extended.reference.path);
            return .{ .value = value, .target = extended };
        }
        return self.captureOperandFallback(handle, unwrapped, depth);
    }

    fn captureAggregateValue(self: *Interpreter, value: Type) Error!Type {
        return switch (value.data) {
            .comptime_value => |comptime_value| switch (comptime_value.data) {
                .reference => |reference| try self.readReference(reference) orelse value,
                .pointee => |pointee| pointee.value,
                else => value,
            },
            else => value,
        };
    }

    fn aggregateFieldAccess(
        self: *Interpreter,
        aggregate: Type,
        field_name: []const u8,
    ) Error!Value.Reference.Access {
        const value = try self.captureAggregateValue(aggregate);
        const aggregate_type = try value.typeOf(self.analyser);
        if (aggregate_type.isTupleType(self.analyser)) {
            const index = std.fmt.parseUnsigned(usize, field_name, 10) catch
                return .{ .field = field_name };
            return .{ .tuple_index = index };
        }
        return .{ .field = field_name };
    }

    fn aggregateIndexAccess(
        self: *Interpreter,
        aggregate: Type,
        index: usize,
    ) Error!Value.Reference.Access {
        const value = try self.captureAggregateValue(aggregate);
        const aggregate_type = try value.typeOf(self.analyser);
        return if (aggregate_type.isTupleType(self.analyser))
            .{ .tuple_index = index }
        else
            .{ .index = index };
    }

    fn aggregateCaptureTarget(self: *Interpreter, operand: CaptureOperand) Error!?CaptureTarget {
        return try self.captureTargetFromPointer(
            operand.value,
            try self.captureAggregateValue(operand.value),
        ) orelse operand.target;
    }

    /// Like `aggregateCaptureTarget`, but does not freeze owned storage. Used when
    /// the location must remain writable until a later load or path freeze.
    fn stableAggregateCaptureTarget(operand: CaptureOperand) ?CaptureTarget {
        if (operand.value.data == .comptime_value) {
            switch (operand.value.data.comptime_value.data) {
                .reference => |reference| return .{ .reference = reference },
                .pointee => |pointee| return .{ .pointee = pointee },
                else => {},
            }
        }
        return operand.target;
    }

    fn captureTargetFromPointer(
        self: *Interpreter,
        pointer: Type,
        value: Type,
    ) Error!?CaptureTarget {
        if (pointer.data != .comptime_value) return null;
        return switch (pointer.data.comptime_value.data) {
            .reference => |reference| .{ .reference = reference },
            .pointee => |pointee| pointee: {
                var updated = pointee;
                updated.value = value;
                break :pointee .{ .pointee = updated };
            },
            .sequence => |sequence| sequence_target: {
                const pointer_type = try pointer.data.comptime_value.ty.instanceUnchecked(self.analyser);
                if (pointer_type.pointerSize(self.analyser) != .one) break :sequence_target null;
                const origin = sequence.origin orelse break :sequence_target null;
                break :sequence_target .{ .pointee = try self.extendPointee(
                    origin,
                    value,
                    try self.aggregateIndexAccess(origin.value, sequence.offset),
                ) };
            },
            else => null,
        };
    }

    fn captureOperandFallback(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        depth: u8,
    ) Error!?CaptureOperand {
        if (try self.referenceForNode(handle, node)) |reference| {
            return .{
                .value = try self.readReference(reference) orelse return null,
                .target = .{ .reference = reference },
            };
        }
        if (try self.staticPointeeTarget(handle, node, depth)) |target| {
            // Type namespaces have no runtime storage to capture. Retain the
            // declaration's specialization instead of materializing its type
            // initializer with the calling function's local bindings.
            const variable = if (target.path.len == 0 and target.declaration.decl == .ast_node)
                target.declaration.handle.tree.fullVarDecl(target.declaration.decl.ast_node)
            else
                null;
            if (variable != null and variable.?.ast.init_node != .none and
                ast.isContainer(&target.declaration.handle.tree, variable.?.ast.init_node.unwrap().?))
            {
                const token_handle: Analyser.TokenWithHandle = .{
                    .handle = target.declaration.handle,
                    .token = target.declaration.nameToken(),
                };
                if (self.bindings.get(token_handle)) |bound| {
                    if (bound.is_type_val) return .{ .value = bound, .target = null };
                }
                if (try target.declaration.resolveType(self.analyser)) |declared| {
                    if (declared.is_type_val) return .{ .value = declared, .target = null };
                }
            }
            const value = try self.staticCaptureValue(handle, node) orelse
                try self.eval(handle, node) orelse return null;
            if (try self.pointeeForTarget(target, value)) |pointee| {
                return .{ .value = value, .target = .{ .pointee = pointee } };
            }
            return .{ .value = value, .target = null };
        }
        return .{ .value = try self.eval(handle, node) orelse return null, .target = null };
    }

    fn extendPointee(
        self: *Interpreter,
        pointee: Value.Pointee,
        value: Type,
        access: Value.Reference.Access,
    ) Error!Value.Pointee {
        const path = try self.analyser.arena.alloc(Value.Reference.Access, pointee.path.len + 1);
        @memcpy(path[0..pointee.path.len], pointee.path);
        path[pointee.path.len] = access;
        var result = pointee;
        result.value = value;
        result.path = path;
        return result;
    }

    fn extendCaptureTarget(
        self: *Interpreter,
        target: CaptureTarget,
        value: Type,
        access: Value.Reference.Access,
    ) Error!CaptureTarget {
        return switch (target) {
            .reference => |reference| .{ .reference = try self.extendReference(reference, access) },
            .pointee => |pointee| .{ .pointee = try self.extendPointee(pointee, value, access) },
        };
    }

    fn pointeeForTarget(
        self: *Interpreter,
        target: StaticPointeeTarget,
        value: Type,
    ) Error!?Value.Pointee {
        if (!target.declaration.isConst()) return null;
        const is_static = try target.declaration.isStatic(self.analyser);
        if (!is_static) {
            const key: Analyser.TokenWithHandle = .{
                .handle = target.declaration.handle,
                .token = target.declaration.nameToken(),
            };
            if (!self.bindings.contains(key)) return null;
        }
        const declaration_node = switch (target.declaration.decl) {
            .ast_node => |node| node,
            else => return null,
        };
        return .{
            .value = value,
            .source = .of(declaration_node, target.declaration.handle),
            .container_type = target.declaration.container_type,
            .path = target.path,
            .is_static = is_static,
            .root_value = if (is_static) null else self.bindings.get(.{
                .handle = target.declaration.handle,
                .token = target.declaration.nameToken(),
            }),
        };
    }

    fn captureTargetPointer(
        self: *Interpreter,
        target: CaptureTarget,
        payload: Type,
        access: ?Value.Reference.Access,
    ) Error!?Type {
        return switch (target) {
            .reference => |reference| self.referenceValue(if (access) |payload_access|
                try self.extendReference(reference, payload_access)
            else
                reference),
            .pointee => |pointee| blk: {
                const result = if (access) |payload_access|
                    try self.extendPointee(pointee, payload, payload_access)
                else result: {
                    var updated = pointee;
                    updated.value = payload;
                    break :result updated;
                };
                const pointer = try self.analyser.resolveAddressOf(true, payload);
                break :blk @as(?Type, try Value.create(
                    self.analyser,
                    try pointer.typeOf(self.analyser),
                    .{ .pointee = result },
                ));
            },
        };
    }

    fn temporaryCaptureTarget(
        _: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        value: Type,
    ) CaptureTarget {
        return .{ .pointee = .{
            .value = value,
            .source = .of(node, handle),
            .container_type = null,
            .path = &.{},
            .is_static = false,
            .temporary_value = value,
        } };
    }

    fn captureTargetOrTemporary(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        operand: CaptureOperand,
    ) ?CaptureTarget {
        return operand.target orelse
            if (Value.isKnown(operand.value, self.analyser, 0))
                self.temporaryCaptureTarget(handle, node, operand.value)
            else
                null;
    }

    fn staticPointeeTarget(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        depth: u8,
    ) Error!?StaticPointeeTarget {
        if (depth == 128) return null;
        const tree = &handle.tree;
        const unwrapped = unwrapGroupedSource(tree, node);
        if (tree.nodeTag(unwrapped) == .@"orelse") {
            const lhs, const rhs = tree.nodeData(unwrapped).node_and_node;
            const value = try self.staticCaptureValue(handle, lhs) orelse return null;
            return switch (try self.optionalValue(value) orelse return null) {
                .payload => {
                    const parent = try self.staticPointeeTarget(handle, lhs, depth + 1) orelse return null;
                    const path = try self.analyser.arena.alloc(Value.Reference.Access, parent.path.len + 1);
                    @memcpy(path[0..parent.path.len], parent.path);
                    path[parent.path.len] = .optional_payload;
                    return .{ .declaration = parent.declaration, .path = path };
                },
                .absent => self.staticPointeeTarget(handle, rhs, depth + 1),
            };
        }
        if (tree.nodeTag(unwrapped) == .@"try" or tree.nodeTag(unwrapped) == .@"catch") {
            const base = switch (tree.nodeTag(unwrapped)) {
                .@"try" => tree.nodeData(unwrapped).node,
                .@"catch" => tree.nodeData(unwrapped).node_and_node[0],
                else => unreachable,
            };
            const value = try self.staticCaptureValue(handle, base) orelse return null;
            if (switch (try self.errorUnionValue(value) orelse return null) {
                .payload => false,
                .failure => true,
            }) return null;
            const parent = try self.staticPointeeTarget(handle, base, depth + 1) orelse return null;
            const path = try self.analyser.arena.alloc(Value.Reference.Access, parent.path.len + 1);
            @memcpy(path[0..parent.path.len], parent.path);
            path[parent.path.len] = .error_union_payload;
            return .{ .declaration = parent.declaration, .path = path };
        }
        if (tree.nodeTag(unwrapped) == .deref) {
            const pointer_node = tree.nodeData(unwrapped).node;
            const evaluated = try self.eval(handle, pointer_node);
            const pointer = if (evaluated != null and evaluated.?.data == .comptime_value and
                evaluated.?.data.comptime_value.data == .pointee)
                evaluated.?
            else
                try self.staticCaptureValue(handle, pointer_node) orelse return null;
            if (pointer.data != .comptime_value or pointer.data.comptime_value.data != .pointee) return null;
            const pointee = pointer.data.comptime_value.data.pointee;
            if (pointee.temporary_value != null) return null;
            return .{
                .declaration = .{
                    .decl = .{ .ast_node = pointee.source.node },
                    .handle = pointee.source.handle,
                    .container_type = pointee.container_type,
                },
                .path = pointee.path,
            };
        }
        sequence_origin: {
            if (tree.nodeTag(unwrapped) != .array_access) break :sequence_origin;
            const base, const index_node = tree.nodeData(unwrapped).node_and_node;
            const evaluated = try self.eval(handle, base) orelse break :sequence_origin;
            const base_type = try (try evaluated.typeOf(self.analyser)).instanceUnchecked(self.analyser);
            const pointer_size = base_type.pointerSize(self.analyser) orelse break :sequence_origin;
            if (pointer_size != .one and pointer_size != .many and pointer_size != .slice) break :sequence_origin;
            const index = try self.staticIndex(handle, index_node) orelse break :sequence_origin;
            if (try self.analyser.resolveBracketAccessType(evaluated, .{ .single = index }) == null)
                break :sequence_origin;
            const value = if (try Value.sequenceAlloc(self.analyser, evaluated) != null)
                evaluated
            else
                try self.staticCaptureValue(handle, base) orelse break :sequence_origin;
            const sequence = try Value.sequenceAlloc(self.analyser, value) orelse break :sequence_origin;
            if (index >= sequence.len) break :sequence_origin;
            if (sequence.origin) |origin| {
                const offset = std.math.add(usize, sequence.offset, index) catch break :sequence_origin;
                const path = try self.analyser.arena.alloc(Value.Reference.Access, origin.path.len + 1);
                @memcpy(path[0..origin.path.len], origin.path);
                path[origin.path.len] = try self.aggregateIndexAccess(origin.value, offset);
                return .{
                    .declaration = .{
                        .decl = .{ .ast_node = origin.source.node },
                        .handle = origin.source.handle,
                        .container_type = origin.container_type,
                    },
                    .path = path,
                };
            }
        }
        if (ast.isBuiltinCall(tree, unwrapped) and
            std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(unwrapped)), "@field"))
        {
            var buffer: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&buffer, unwrapped).?;
            if (params.len != 2) return null;
            const name_node = unwrapGroupedSource(tree, params[1]);
            if (tree.nodeTag(name_node) != .string_literal) return null;
            const name_value = try self.eval(handle, name_node) orelse return null;
            if (name_value.data != .string_value) return null;
            const base_value = try self.analyser.resolveTypeOfNode(.{
                .node_handle = .of(params[0], handle),
                .container_type = self.container_type,
            });
            const parent = try self.staticPointeeTarget(handle, params[0], depth + 1) orelse return null;
            const path = try self.analyser.arena.alloc(Value.Reference.Access, parent.path.len + 1);
            @memcpy(path[0..parent.path.len], parent.path);
            path[parent.path.len] = if (base_value) |aggregate|
                try self.aggregateFieldAccess(aggregate, name_value.data.string_value.bytes)
            else
                .{ .field = name_value.data.string_value.bytes };
            return .{ .declaration = parent.declaration, .path = path };
        }
        if (try self.analyser.resolveDeclarationOfNode(.of(unwrapped, handle))) |resolved| {
            var declaration = resolved;
            if (declaration.container_type == null and self.container_type != null and
                tree.nodeTag(unwrapped) == .identifier)
            {
                const name = try self.analyser.identifierTokenName(tree, tree.nodeMainToken(unwrapped)) orelse return null;
                if (try self.container_type.?.lookupSymbol(self.analyser, name)) |specialized| {
                    if (declaration.eql(specialized)) declaration = specialized;
                }
            }
            return .{ .declaration = declaration, .path = &.{} };
        }
        const base, const access: Value.Reference.Access = switch (tree.nodeTag(unwrapped)) {
            .field_access => blk: {
                const base, const name_token = tree.nodeData(unwrapped).node_and_token;
                const name = try self.analyser.identifierTokenName(tree, name_token) orelse return null;
                const base_value = try self.analyser.resolveTypeOfNode(.{
                    .node_handle = .of(base, handle),
                    .container_type = self.container_type,
                });
                const field_access: Value.Reference.Access = if (base_value) |aggregate|
                    try self.aggregateFieldAccess(aggregate, name)
                else
                    .{ .field = name };
                break :blk .{ base, field_access };
            },
            .array_access => blk: {
                const base, const index_node = tree.nodeData(unwrapped).node_and_node;
                const index = try self.staticIndex(handle, index_node) orelse return null;
                const base_value = try self.analyser.resolveTypeOfNode(.{
                    .node_handle = .of(base, handle),
                    .container_type = self.container_type,
                });
                const index_access: Value.Reference.Access = if (base_value) |aggregate|
                    try self.aggregateIndexAccess(aggregate, index)
                else
                    .{ .index = index };
                break :blk .{ base, index_access };
            },
            .unwrap_optional => .{ tree.nodeData(unwrapped).node_and_token[0], .optional_payload },
            else => return null,
        };
        const parent = try self.staticPointeeTarget(handle, base, depth + 1) orelse return null;
        const path = try self.analyser.arena.alloc(Value.Reference.Access, parent.path.len + 1);
        @memcpy(path[0..parent.path.len], parent.path);
        path[parent.path.len] = access;
        return .{ .declaration = parent.declaration, .path = path };
    }

    fn staticIndex(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?usize {
        if (!isPureStaticIntegerExpression(&handle.tree, node, 0)) return null;
        return self.integer(handle, node);
    }

    fn isPureStaticIntegerExpression(tree: *const Ast, node: Ast.Node.Index, depth: u8) bool {
        if (depth == 128) return false;
        const unwrapped = unwrapGroupedSource(tree, node);
        return switch (tree.nodeTag(unwrapped)) {
            .number_literal, .identifier => true,
            .negation, .negation_wrap, .bit_not => isPureStaticIntegerExpression(tree, tree.nodeData(unwrapped).node, depth + 1),
            .mul,
            .div,
            .mod,
            .mul_wrap,
            .mul_sat,
            .add,
            .sub,
            .add_wrap,
            .sub_wrap,
            .add_sat,
            .sub_sat,
            .shl,
            .shl_sat,
            .shr,
            .bit_and,
            .bit_xor,
            .bit_or,
            => blk: {
                const lhs, const rhs = tree.nodeData(unwrapped).node_and_node;
                break :blk isPureStaticIntegerExpression(tree, lhs, depth + 1) and
                    isPureStaticIntegerExpression(tree, rhs, depth + 1);
            },
            else => false,
        };
    }

    fn isTemporaryAddressOperand(tree: *const Ast, node: Ast.Node.Index, depth: u8) bool {
        if (depth == 128) return false;
        const unwrapped = unwrapGroupedSource(tree, node);
        return switch (tree.nodeTag(unwrapped)) {
            .@"comptime",
            .call,
            .call_comma,
            .call_one,
            .call_one_comma,
            .if_simple,
            .@"if",
            .@"switch",
            .switch_comma,
            .@"for",
            .for_simple,
            .@"while",
            .while_simple,
            .while_cont,
            .block,
            .block_semicolon,
            .block_two,
            .block_two_semicolon,
            .@"orelse",
            .@"catch",
            .@"try",
            .array_mult,
            .array_cat,
            => true,
            .field_access => isTemporaryAddressOperand(tree, tree.nodeData(unwrapped).node_and_token[0], depth + 1),
            .array_access => isTemporaryAddressOperand(tree, tree.nodeData(unwrapped).node_and_node[0], depth + 1),
            .unwrap_optional => isTemporaryAddressOperand(tree, tree.nodeData(unwrapped).node_and_token[0], depth + 1),
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => ast.isBuiltinCall(tree, unwrapped) and
                std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(unwrapped)), "@as"),
            else => false,
        };
    }

    pub fn enterExpression(self: *Interpreter) bool {
        return self.enterExpressionWithLimit(128);
    }

    pub fn enterExpressionWithLimit(self: *Interpreter, max_depth: usize) bool {
        if (self.pending_flow != null or self.budget.expression_depth >= max_depth or !self.tick()) return false;
        self.budget.expression_depth += 1;
        return true;
    }

    pub fn leaveExpression(self: *Interpreter) void {
        self.budget.expression_depth -= 1;
    }

    pub fn evaluateFieldDefault(analyser: *Analyser, decl: Analyser.DeclWithHandle) Error!?Type {
        const field_node = switch (decl.decl) {
            .ast_node => |node| node,
            else => return null,
        };
        const field = decl.handle.tree.fullContainerField(field_node) orelse return null;
        const value_node = field.ast.value_expr.unwrap() orelse return null;
        var budget: Budget = .{};
        var child: Interpreter = .{
            .analyser = analyser,
            .bindings = if (analyser.generic_bindings) |bindings| try bindings.clone(analyser.arena) else .empty,
            .container_type = decl.container_type,
            .budget = if (analyser.comptime_interpreter) |parent| parent.budget else &budget,
        };
        var display_bindings = if (analyser.display_bindings) |bindings| try bindings.clone(analyser.arena) else Analyser.TokenToNodeMap.empty;
        if (decl.container_type) |container| {
            if (container.data == .container) {
                const info = container.data.container;
                for (info.bound_params.keys(), info.bound_params.values()) |key, value| {
                    try child.bindings.put(analyser.arena, key, value);
                }
                for (info.display_params.keys(), info.display_params.values()) |key, value| {
                    try display_bindings.put(analyser.arena, key, value);
                }
            }
        }
        if (!child.enterExpression()) return null;
        defer child.leaveExpression();
        const old_interpreter = analyser.comptime_interpreter;
        const old_bindings = analyser.generic_bindings;
        const old_display_bindings = analyser.display_bindings;
        const old_values = analyser.evaluate_comptime_values;
        const old_numbers = analyser.resolve_number_literal_values;
        const old_flow = analyser.evaluate_comptime_control_flow;
        analyser.comptime_interpreter = &child;
        analyser.generic_bindings = &child.bindings;
        analyser.display_bindings = &display_bindings;
        analyser.evaluate_comptime_values = true;
        analyser.resolve_number_literal_values = true;
        analyser.evaluate_comptime_control_flow = true;
        defer {
            analyser.comptime_interpreter = old_interpreter;
            analyser.generic_bindings = old_bindings;
            analyser.display_bindings = old_display_bindings;
            analyser.evaluate_comptime_values = old_values;
            analyser.resolve_number_literal_values = old_numbers;
            analyser.evaluate_comptime_control_flow = old_flow;
        }
        const field_value = try decl.resolveType(analyser) orelse return null;
        return child.evaluateTypedExpression(decl.handle, value_node, try field_value.typeOf(analyser));
    }

    pub fn evaluateExpression(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?Type {
        return self.eval(handle, node);
    }

    pub fn evaluateSourceValue(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?Type {
        var buffer: [2]Ast.Node.Index = undefined;
        if (handle.tree.fullStructInit(&buffer, node)) |literal| {
            if (literal.ast.type_expr.unwrap()) |type_node| {
                const ty = try self.eval(handle, type_node) orelse return null;
                if (ty.isStructType(self.analyser) or self.isUnionType(ty)) return self.evaluateStructInit(handle, ty, literal.ast.fields);
            }
        }
        const source = try self.evalSource(handle, node) orelse return null;
        return source.value;
    }

    pub fn evaluateTupleElement(analyser: *Analyser, handle: *Handle, node: Ast.Node.Index) Error!?Type {
        if (analyser.comptime_interpreter) |interpreter| return interpreter.evaluateSourceValue(handle, node);
        var budget: Budget = .{};
        var interpreter: Interpreter = .{
            .analyser = analyser,
            .bindings = if (analyser.generic_bindings) |bindings| try bindings.clone(analyser.arena) else .empty,
            .budget = &budget,
        };
        if (!interpreter.enterExpression()) return null;
        defer interpreter.leaveExpression();
        const old_bindings = analyser.generic_bindings;
        analyser.generic_bindings = &interpreter.bindings;
        analyser.comptime_interpreter = &interpreter;
        defer {
            analyser.generic_bindings = old_bindings;
            analyser.comptime_interpreter = null;
        }
        return interpreter.evaluateSourceValue(handle, node);
    }

    pub fn evaluateTypedExpression(self: *Interpreter, handle: *Handle, node: Ast.Node.Index, destination: Type) Error!?Type {
        const evaluated = try self.evalTypedSource(handle, node, destination) orelse return null;
        return self.coerceAssignmentFromSource(handle, destination, evaluated.value, evaluated.source_node, null);
    }

    pub fn evaluateArrayInit(self: *Interpreter, handle: *Handle, destination: Type, elements: []const Ast.Node.Index) Error!?Type {
        return self.evaluateArrayInitWithTarget(handle, destination, elements, null, true);
    }

    fn evaluateArrayInitWithTarget(self: *Interpreter, handle: *Handle, destination: Type, elements: []const Ast.Node.Index, target: ?*Value.Reference, coerce_elements: bool) Error!?Type {
        const len = self.assignmentAggregateLength(destination) orelse return null;
        if (len != elements.len or len > self.budget.steps) return destination.instanceTypeVal(self.analyser);
        // Literal elements cannot observe earlier stores. Build those arrays
        // once instead of copying their backing storage for every element.
        const needs_element_stores = target != null and for (elements) |element| {
            if (!isLiteralInitializer(&handle.tree, element, 0)) break true;
        } else false;
        if (needs_element_stores) {
            const reference = target.?;
            if (!try self.materializeAggregateReference(handle, .{ .target = reference, .ty = destination })) return null;
            for (elements, 0..) |element, index| {
                const access: Value.Reference.Access = if (destination.isTupleType(self.analyser)) .{ .tuple_index = index } else .{ .index = index };
                const element_type = try self.assignmentChildType(destination, access) orelse return null;
                _ = try self.evalSourceWithResultLocation(handle, element, .{ .reference = .{
                    .target = try self.extendReference(reference, access),
                    .ty = element_type,
                } }) orelse return null;
            }
            return self.readReference(reference);
        }
        const values = try self.analyser.arena.alloc(Type, len);
        for (elements, values, 0..) |element, *value, index| {
            const element_type = try self.assignmentChildType(destination, .{ .index = index }) orelse return null;
            value.* = if (coerce_elements)
                try self.evaluateTypedExpression(handle, element, element_type) orelse
                    try element_type.instanceTypeVal(self.analyser) orelse return null
            else if (try self.evalTypedSource(handle, element, element_type)) |evaluated|
                evaluated.value
            else
                try element_type.instanceTypeVal(self.analyser) orelse return null;
        }
        if (!coerce_elements) return @as(?Type, try Value.create(self.analyser, destination, .{ .array = values }));
        if (destination.ipIndex()) |type_index| intern: {
            const indices = try self.analyser.arena.alloc(InternPool.Index, len);
            for (values, indices) |value, *index| {
                if (value.data != .ip_index) break :intern;
                index.* = value.ipIndex() orelse try self.analyser.ip.getUnknown(value.data.ip_index.type);
            }
            const aggregate = try self.analyser.ip.get(.{ .aggregate = .{
                .ty = type_index,
                .values = try self.analyser.ip.getIndexSlice(indices),
            } });
            return Type.fromIP(self.analyser, type_index, aggregate);
        }
        return @as(?Type, try Value.create(self.analyser, destination, .{ .array = values }));
    }

    fn isLiteralInitializer(tree: *const Ast, node: Ast.Node.Index, depth: u8) bool {
        if (depth == 64) return false;
        return switch (tree.nodeTag(node)) {
            .number_literal, .char_literal, .string_literal, .multiline_string_literal, .enum_literal => true,
            .identifier => blk: {
                const name = tree.tokenSlice(tree.nodeMainToken(node));
                break :blk std.mem.eql(u8, name, "true") or std.mem.eql(u8, name, "false") or
                    std.mem.eql(u8, name, "null") or std.mem.eql(u8, name, "undefined");
            },
            .grouped_expression => isLiteralInitializer(tree, tree.nodeData(node).node_and_token[0], depth + 1),
            .negation => isLiteralInitializer(tree, tree.nodeData(node).node, depth + 1),
            else => false,
        };
    }

    fn isUnionType(self: *Interpreter, ty: Type) bool {
        if (ty.isUnionType()) return true;
        const index = ty.ipIndex() orelse return false;
        return self.analyser.ip.zigTypeTag(index) == .@"union";
    }

    pub fn evaluateStructInit(self: *Interpreter, handle: *Handle, destination: Type, field_nodes: []const Ast.Node.Index) Error!?Type {
        return self.evaluateStructInitWithTarget(handle, destination, field_nodes, null, true);
    }

    fn evaluateStructInitWithTarget(self: *Interpreter, handle: *Handle, destination: Type, field_nodes: []const Ast.Node.Index, target: ?*Value.Reference, coerce_union_payload: bool) Error!?Type {
        const analyser = self.analyser;
        const tree = &handle.tree;
        const is_union = self.isUnionType(destination);
        if (is_union and field_nodes.len != 1) return destination.instanceTypeVal(analyser);
        if (!is_union and !destination.isStructType(analyser)) return destination.instanceTypeVal(analyser);
        const ip_struct = if (destination.ipIndex()) |index| switch (analyser.ip.indexToKey(index)) {
            .struct_type => |struct_index| analyser.ip.getStruct(struct_index),
            else => null,
        } else null;
        const len = if (ip_struct) |info| info.fields.count() else field_nodes.len;
        if (field_nodes.len > len or len > self.budget.steps) return destination.instanceTypeVal(analyser);
        // Literal initializers cannot observe earlier field stores, so the
        // aggregate can be built directly and written to the result location
        // once instead of writing every field through it.
        const all_literal_initializers = !is_union and for (field_nodes) |field_node| {
            if (!isLiteralInitializer(tree, field_node, 0)) break false;
        } else true;
        if (target) |reference| {
            if (is_union) {
                const name = try analyser.identifierTokenName(tree, tree.firstToken(field_nodes[0]) - 2) orelse return null;
                const field_type = try self.assignmentChildType(destination, .{ .field = name }) orelse return null;
                const current = try self.readReference(reference) orelse return null;
                const active = try analyser.resolveKnownUnionFieldName(current);
                const value = if (active != null and std.mem.eql(u8, active.?, name))
                    try analyser.resolveFieldAccess(current, name) orelse return null
                else
                    try field_type.instanceTypeVal(analyser) orelse return null;
                const fields = try analyser.arena.dupe(Value.Field, &.{.{ .name = name, .value = value }});
                if (!try self.writeReference(handle, reference, try Value.create(analyser, destination, .{ .fields = fields }), null)) return null;
            } else if (!all_literal_initializers) {
                if (!try self.materializeAggregateReference(handle, .{ .target = reference, .ty = destination })) return null;
            }
        }
        const fields = try Analyser.allocUninitialized(Value.Field, analyser.arena, len);
        // Generated containers carry an indexed field list. Track initialized
        // positions in a bitset so wide literals avoid repeated name hashing.
        const generated_fields: ?[]const Analyser.GeneratedField =
            if (destination.ipIndex()) |index| analyser.generated_struct_fields.get(index) else null;
        const generated_field_index: ?*const FieldIndex =
            if (generated_fields != null) analyser.generated_field_indexes.get(destination.ipIndex().?) orelse null else null;
        const initialized_positions: ?[]u64 = if (generated_fields) |generated| blk: {
            const bits = try analyser.arena.alloc(u64, (generated.len + 63) / 64);
            @memset(bits, 0);
            break :blk bits;
        } else null;
        // The map only lives for this initializer, so the arena reclaims it
        // without a separate deinit pass.
        var initialized: std.StringHashMapUnmanaged(void) = .empty;
        // A literal whose fields match the source container's declaration
        // order can take each field type from the member declaration instead
        // of resolving the name through the document scope.
        const source_members: ?struct {
            handle: *Handle,
            type_exprs: []const Ast.Node.OptionalIndex,
            name_tokens: []const Ast.TokenIndex,
        } = blk: {
            if (generated_fields != null or is_union) break :blk null;
            if (destination.data != .container) break :blk null;
            const scope_handle = destination.data.container.scope_handle;
            const container_tree = &scope_handle.handle.tree;
            var decl_buffer: [2]Ast.Node.Index = undefined;
            const container_decl = container_tree.fullContainerDecl(&decl_buffer, scope_handle.toNode()) orelse break :blk null;
            if (container_decl.ast.members.len != field_nodes.len) break :blk null;
            const type_exprs = try Analyser.allocUninitialized(Ast.Node.OptionalIndex, analyser.arena, container_decl.ast.members.len);
            const name_tokens = try Analyser.allocUninitialized(Ast.TokenIndex, analyser.arena, container_decl.ast.members.len);
            for (container_decl.ast.members, 0..) |member, member_index| {
                const container_field = container_tree.fullContainerField(member) orelse break :blk null;
                type_exprs[member_index] = container_field.ast.type_expr;
                name_tokens[member_index] = container_field.ast.main_token;
            }
            break :blk .{
                .handle = scope_handle.handle,
                .type_exprs = type_exprs,
                .name_tokens = name_tokens,
            };
        };
        // A positional literal cannot contain duplicate names unless the
        // container declares duplicates, so the field index can detect them.
        const skip_duplicate_map = source_members != null and len >= FieldIndex.minimum_fields;
        // Source containers hash every literal field name. Reserve the final
        // size up front so the map does not rehash repeatedly while growing.
        if (generated_fields == null and !skip_duplicate_map)
            try initialized.ensureTotalCapacity(analyser.arena, @intCast(field_nodes.len));
        // When the literal fields appear in declaration order the resulting
        // aggregate can share the generated container's field index.
        var declaration_order = generated_fields != null;
        for (field_nodes, fields[0..field_nodes.len], 0..) |field_node, *field, index| {
            const name_token = tree.firstToken(field_node) - 2;
            const name = try analyser.identifierTokenName(tree, name_token) orelse return null;
            var position: ?usize = null;
            if (generated_fields) |generated| {
                position = FieldIndex.lookup(generated_field_index, generated, name);
                if (position) |p| {
                    if (p != index) declaration_order = false;
                    const bits = initialized_positions.?;
                    const mask = @as(u64, 1) << @intCast(p % 64);
                    if (bits[p / 64] & mask != 0) return destination.instanceTypeVal(analyser);
                    bits[p / 64] |= mask;
                } else declaration_order = false;
            }
            if (position == null and !skip_duplicate_map) {
                const entry = try initialized.getOrPut(analyser.arena, name);
                if (entry.found_existing) return destination.instanceTypeVal(analyser);
            }
            const field_type: Type = if (position) |p| generated_fields.?[p].typeValue() else fast: {
                if (source_members) |source| {
                    const member_name = try analyser.identifierTokenName(&source.handle.tree, source.name_tokens[index]) orelse
                        break :fast try self.assignmentChildType(destination, .{ .field = name }) orelse
                            return destination.instanceTypeVal(analyser);
                    if (std.mem.eql(u8, member_name, name)) {
                        if (source.type_exprs[index].unwrap()) |type_node| {
                            if (try analyser.primitiveTypeExprNode(source.handle, type_node)) |primitive|
                                break :fast primitive;
                        }
                    }
                }
                break :fast try self.assignmentChildType(destination, .{ .field = name }) orelse
                    return destination.instanceTypeVal(analyser);
            };
            const comptime_default: ?Type = if (position) |p| blk: {
                const generated = generated_fields.?[p];
                break :blk if (generated.is_comptime) generated.defaultValue() else null;
            } else if (try self.containerHasComptimeFields(&destination))
                try self.comptimeFieldDefault(destination, name)
            else
                null;
            if (comptime_default) |default| {
                const value = try self.evaluateTypedExpression(handle, field_node, field_type) orelse return destination.instanceTypeVal(analyser);
                if (!value.eql(default)) return destination.instanceTypeVal(analyser);
                field.* = .{ .name = name, .value = default };
                continue;
            }
            if (target) |reference| {
                if (!all_literal_initializers) {
                    _ = try self.evalSourceWithResultLocation(handle, field_node, .{ .reference = .{
                        .target = try self.extendReference(reference, .{ .field = name }),
                        .ty = field_type,
                    } }) orelse return null;
                    field.name = name;
                    continue;
                }
            }
            if (try self.literalValueWithType(handle, field_node, field_type)) |literal| {
                field.* = .{ .name = name, .value = literal };
                continue;
            }
            const evaluated = try self.evalTypedSource(handle, field_node, field_type) orelse return destination.instanceTypeVal(analyser);
            field.* = .{
                .name = name,
                // Untyped union literals retain their source types until the
                // caller applies assignment or argument coercion.
                .value = if (is_union and !coerce_union_payload) evaluated.value else try self.coerceFromSource(handle, field_type, evaluated.value, evaluated.source_node, null, !is_union) orelse
                    return destination.instanceTypeVal(analyser),
            };
        }
        if (target) |reference| {
            if (!all_literal_initializers) {
                // Later initializers may mutate fields that were already written.
                const current = try self.readReference(reference) orelse return null;
                for (fields[0..field_nodes.len]) |*field| {
                    field.value = try analyser.resolveFieldAccess(current, field.name) orelse return null;
                }
            }
        }
        if (ip_struct) |info| {
            var next = field_nodes.len;
            for (info.fields.keys(), info.fields.values(), 0..) |name_index, field, index| {
                const name = try analyser.ip.string_pool.stringToSliceAlloc(analyser.store.io, analyser.arena, name_index);
                const is_initialized = if (initialized_positions) |bits|
                    index / 64 < bits.len and
                        bits[index / 64] & (@as(u64, 1) << @intCast(index % 64)) != 0
                else
                    initialized.contains(name);
                if (is_initialized) continue;
                const default = if (generated_fields) |generated| generated[index].defaultValue() else null;
                fields[next] = .{
                    .name = name,
                    .value = default orelse if (field.default_value != .none)
                        Type.fromIP(analyser, field.ty, field.default_value)
                    else
                        return destination.instanceTypeVal(analyser),
                };
                next += 1;
            }
        }
        if (declaration_order) {
            return @as(?Type, try Value.createSharingIndex(analyser, destination, .{ .fields = fields }, generated_field_index));
        }
        const result = try Value.create(analyser, destination, .{ .fields = fields });
        if (skip_duplicate_map) {
            if (result.data.comptime_value.field_index) |field_index| {
                // The positional pairing only guarantees unique names when
                // the container itself declares them once.
                if (field_index.has_duplicates) return destination.instanceTypeVal(analyser);
            }
        }
        return result;
    }

    fn comptimeFieldDefault(self: *Interpreter, destination: Type, name: []const u8) Error!?Type {
        if (destination.ipIndex()) |index| {
            const fields = self.analyser.generated_struct_fields.get(index) orelse return null;
            const field_index = self.analyser.generated_field_indexes.get(index) orelse null;
            const position = FieldIndex.lookup(field_index, fields, name) orelse return null;
            const field = fields[position];
            return if (field.is_comptime) field.defaultValue() else null;
        }
        const instance = try destination.instanceTypeVal(self.analyser) orelse return null;
        const declaration = try self.analyser.lookupSymbolContainer(instance, name, .field) orelse return null;
        const node = switch (declaration.decl) {
            .ast_node => |node| node,
            else => return null,
        };
        const field = declaration.handle.tree.fullContainerField(node) orelse return null;
        if (field.comptime_token == null) return null;
        return evaluateFieldDefault(self.analyser, declaration);
    }

    /// Whether the container declares any `comptime` fields. Answers are
    /// cached per container because wide generated bodies write every field.
    /// Kept small so the per-write answer check can inline.
    fn containerHasComptimeFields(self: *Interpreter, destination: *const Type) Error!bool {
        const ip_index = switch (destination.data) {
            .ip_index => |payload| payload.index,
            else => null,
        };
        const key: ComptimeContainerKey = if (ip_index) |index|
            .{ .ip = index }
        else if (destination.data == .container)
            .{ .scope = destination.data.container.scope_handle }
        else
            return true;
        // Writes to one aggregate arrive consecutively, so the last answer
        // usually applies without hashing the container key again.
        if (self.last_comptime_fields) |last| {
            if (ComptimeContainerKey.Context.eql(.{}, last.key, key)) return last.value;
        }
        return self.containerHasComptimeFieldsUncached(key, ip_index);
    }

    fn containerHasComptimeFieldsUncached(
        self: *Interpreter,
        key: ComptimeContainerKey,
        ip_index: ?InternPool.Index,
    ) Error!bool {
        if (self.container_comptime_fields.get(key)) |cached| {
            self.last_comptime_fields = .{ .key = key, .value = cached };
            return cached;
        }
        const result: bool = blk: {
            if (ip_index) |index| {
                if (self.analyser.generated_struct_fields.get(index)) |fields| {
                    for (fields) |field| if (field.is_comptime) break :blk true;
                    break :blk false;
                }
                switch (self.analyser.ip.indexToKey(index)) {
                    .struct_type => |struct_index| {
                        for (self.analyser.ip.getStruct(struct_index).fields.values()) |field| {
                            if (field.is_comptime) break :blk true;
                        }
                        break :blk false;
                    },
                    else => break :blk true,
                }
            }
            const scope_handle = switch (key) {
                .scope => |scope_handle| scope_handle,
                .ip => break :blk true,
            };
            const tree = &scope_handle.handle.tree;
            var buffer: [2]Ast.Node.Index = undefined;
            const declaration = tree.fullContainerDecl(&buffer, scope_handle.toNode()) orelse break :blk true;
            for (declaration.ast.members) |member| {
                const field = tree.fullContainerField(member) orelse continue;
                if (field.comptime_token != null) break :blk true;
            }
            break :blk false;
        };
        try self.container_comptime_fields.put(self.analyser.arena, key, result);
        self.last_comptime_fields = .{ .key = key, .value = result };
        return result;
    }

    pub fn evaluateAs(self: *Interpreter, handle: *Handle, params: []const Ast.Node.Index) Error!?Type {
        if (params.len != 2) return null;
        const destination = try self.eval(handle, params[0]) orelse return null;
        const evaluated = try self.evalTypedSource(handle, params[1], destination) orelse return null;
        return self.coerceFromSource(
            handle,
            destination,
            evaluated.value,
            evaluated.source_node,
            null,
            self.optionalPayloadType(destination) != null,
        );
    }

    pub fn evaluateUnionInit(self: *Interpreter, handle: *Handle, params: []const Ast.Node.Index) Error!?Type {
        if (params.len != 3) return null;
        const union_type = try self.eval(handle, params[0]) orelse return null;
        const field_name = try self.eval(handle, params[1]) orelse return null;
        const fallback = try union_type.instanceTypeVal(self.analyser);
        if (!union_type.is_type_val or !self.isUnionType(union_type)) return fallback;
        if (field_name.data != .string_value) return fallback;
        const name = field_name.data.string_value.bytes;
        const field_type = try self.assignmentChildType(union_type, .{ .field = name }) orelse return fallback;
        const evaluated = try self.evalTypedSource(handle, params[2], field_type) orelse return fallback;
        const value = try self.coerceFromSource(handle, field_type, evaluated.value, evaluated.source_node, null, false) orelse return fallback;
        const fields = try self.analyser.arena.alloc(Value.Field, 1);
        fields[0] = .{ .name = name, .value = value };
        return @as(?Type, try Value.create(self.analyser, union_type, .{ .fields = fields }));
    }

    fn tick(self: *Interpreter) bool {
        if (self.budget.steps == 0) return false;
        self.budget.steps -= 1;
        return true;
    }

    fn run(self: *Interpreter, handle: *Handle, body: Ast.Node.Index) Error!Flow {
        if (self.budget.depth >= 32 or !self.tick()) return .unknown;
        self.budget.depth += 1;
        defer self.budget.depth -= 1;
        const old_interpreting_function = self.interpreting_function;
        self.interpreting_function = true;
        defer self.interpreting_function = old_interpreting_function;
        const analyser = self.analyser;
        const old_interpreter = analyser.comptime_interpreter;
        const old_bindings = analyser.generic_bindings;
        const old_values = analyser.evaluate_comptime_values;
        const old_numbers = analyser.resolve_number_literal_values;
        const old_flow = analyser.evaluate_comptime_control_flow;
        analyser.comptime_interpreter = self;
        analyser.generic_bindings = &self.bindings;
        analyser.evaluate_comptime_values = true;
        analyser.resolve_number_literal_values = true;
        analyser.evaluate_comptime_control_flow = true;
        defer {
            analyser.comptime_interpreter = old_interpreter;
            analyser.generic_bindings = old_bindings;
            analyser.evaluate_comptime_values = old_values;
            analyser.resolve_number_literal_values = old_numbers;
            analyser.evaluate_comptime_control_flow = old_flow;
        }
        return self.statement(handle, body);
    }

    fn expressionResult(self: *Interpreter, flow: Flow) ?EvaluatedSource {
        return switch (flow) {
            .next => .{
                .value = Type.fromIP(self.analyser, .void_type, .void_value),
                .source_node = null,
            },
            .value => |result| result,
            .returned, .stopped, .continued => {
                self.pending_flow = flow;
                return null;
            },
            .unknown => null,
        };
    }

    fn eval(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?Type {
        if (self.pending_flow != null) return null;
        if (!self.tick()) return null;
        if (self.analyser.typeof_comptime_values) |values| {
            if (values.get(.of(node, handle))) |cached| return cached;
        }
        if (handle.tree.nodeTag(node) == .number_literal) {
            return self.analyser.resolveNumberLiteralValue(handle, node);
        }
        var block_buffer: [2]Ast.Node.Index = undefined;
        if (handle.tree.blockStatements(&block_buffer, node) != null) {
            const result = self.expressionResult(try self.block(handle, node, .none, false)) orelse return null;
            return result.value;
        }
        if (ast.isContainer(&handle.tree, node)) {
            const value = try self.analyser.resolveTypeOfNode(.of(node, handle)) orelse return null;
            const result = try self.captureBindings(value);
            if (result.isUnionType()) {
                try self.analyser.captureSourceUnionSafety(.of(node, handle), result);
            }
            return result;
        }
        switch (handle.tree.nodeTag(node)) {
            .address_of => {
                const operand = handle.tree.nodeData(node).node;
                if (handle.tree.nodeTag(operand) == .deref) {
                    const pointer = try self.eval(handle, handle.tree.nodeData(operand).node) orelse return null;
                    if (pointer.data == .comptime_value and
                        (try pointer.data.comptime_value.ty.instanceUnchecked(self.analyser)).pointerSize(self.analyser) == .one and
                        try self.analyser.resolveDerefType(pointer) != null and
                        (pointer.data.comptime_value.data == .reference or
                            pointer.data.comptime_value.data == .pointee)) return pointer;
                }
                if (handle.tree.nodeTag(operand) == .array_access) {
                    const base, const index_node = handle.tree.nodeData(operand).node_and_node;
                    const base_operand = try self.captureOperand(handle, base, 0);
                    if (base_operand) |captured| {
                        const pointer_size = if (captured.value.data == .comptime_value)
                            (try captured.value.data.comptime_value.ty.instanceUnchecked(self.analyser)).pointerSize(self.analyser)
                        else
                            null;
                        if (pointer_size == .one or pointer_size == .many or pointer_size == .slice) {
                            const index = try self.integer(handle, index_node) orelse return null;
                            if (try Value.sequenceAlloc(self.analyser, captured.value)) |sequence| {
                                if (index > sequence.len) return null;
                                if (try self.sequenceElementPointer(captured.value, index)) |pointer| return pointer;
                            }
                            if (try self.captureTargetFromPointer(
                                captured.value,
                                try self.captureAggregateValue(captured.value),
                            )) |target| {
                                const current = switch (target) {
                                    .reference => |reference| try self.readReference(reference) orelse return null,
                                    .pointee => |pointee| pointee.value,
                                };
                                const items = try self.mutableElements(current) orelse return null;
                                if (index >= items.len) return null;
                                return self.captureTargetPointer(
                                    target,
                                    items[index],
                                    try self.aggregateIndexAccess(current, index),
                                );
                            }
                        }
                    }
                }
                if (try self.address(handle, operand)) |value| return value;
                const temporary_operand = unwrapGroupedSource(&handle.tree, operand);
                if (ast.isBuiltinCall(&handle.tree, temporary_operand) and
                    std.mem.eql(u8, handle.tree.tokenSlice(handle.tree.nodeMainToken(temporary_operand)), "@as"))
                {
                    const value = try self.eval(handle, operand) orelse return null;
                    const pointer = try self.analyser.resolveAddressOf(true, value);
                    const target = self.temporaryCaptureTarget(handle, operand, value);
                    return @as(?Type, try Value.create(self.analyser, try pointer.typeOf(self.analyser), .{ .pointee = target.pointee }));
                }
                const pointer = try self.analyser.resolveTypeOfNode(.of(node, handle)) orelse return null;
                const destination = try pointer.typeOf(self.analyser);
                return try self.coerceFromSource(handle, destination, pointer, node, null, false) orelse pointer;
            },
            .@"return", .@"break", .@"continue" => {
                _ = self.expressionResult(try self.statement(handle, node));
                return null;
            },
            .@"comptime", .@"nosuspend" => return self.eval(handle, handle.tree.nodeData(node).node),
            .grouped_expression => return self.eval(handle, handle.tree.nodeData(node).node_and_token[0]),
            .if_simple, .@"if" => {
                const target = try self.ifTarget(handle, node) orelse
                    return self.analyser.resolveTypeOfNode(.of(node, handle));
                return switch (target) {
                    .none => Type.fromIP(self.analyser, .void_type, .void_value),
                    .node => |target_node| self.eval(handle, target_node),
                };
            },
            .for_simple, .@"for" => {
                const result = self.expressionResult(try self.forLoop(handle, handle.tree.fullFor(node).?, true, .none, false)) orelse return null;
                return result.value;
            },
            .while_simple, .while_cont, .@"while" => {
                const result = self.expressionResult(try self.whileLoop(handle, ast.fullWhile(&handle.tree, node).?, true, .none, false)) orelse return null;
                return result.value;
            },
            .@"switch", .switch_comma => {
                if (handle.tree.switchFull(node).label_token != null) {
                    const result = self.expressionResult(try self.switchLoop(handle, node, true, .none, false)) orelse return null;
                    return result.value;
                }
                const target = try self.switchTarget(handle, node) orelse
                    return self.analyser.resolveTypeOfNode(.of(node, handle));
                return self.eval(handle, target);
            },
            .@"orelse" => {
                const lhs, const rhs = handle.tree.nodeData(node).node_and_node;
                const optional = try self.eval(handle, lhs) orelse return null;
                return switch (try self.optionalValue(optional) orelse
                    return self.analyser.resolveTypeOfNode(.of(node, handle))) {
                    .absent => self.eval(handle, rhs),
                    .payload => |payload| payload,
                };
            },
            .@"catch" => {
                const lhs, const rhs = handle.tree.nodeData(node).node_and_node;
                const error_union = try self.eval(handle, lhs) orelse return null;
                return switch (try self.errorUnionValue(error_union) orelse
                    return self.analyser.resolveTypeOfNode(.of(node, handle))) {
                    .payload => |payload| payload,
                    .failure => |failure| {
                        if (self.catchCaptureToken(handle, node)) |token| try self.bind(handle, token, failure);
                        return self.eval(handle, rhs);
                    },
                };
            },
            .@"try" => {
                const error_union = try self.eval(handle, handle.tree.nodeData(node).node) orelse return null;
                return switch (try self.errorUnionValue(error_union) orelse return null) {
                    .payload => |payload| payload,
                    .failure => |failure| {
                        self.pending_flow = .{ .returned = .{ .value = failure, .source_node = null } };
                        return null;
                    },
                };
            },
            .unwrap_optional => {
                if (try self.isLocalReferenceExpression(handle, node, 0)) {
                    const reference = try self.referenceForNode(handle, node) orelse return null;
                    return self.readReference(reference);
                }
                const optional = try self.eval(handle, handle.tree.nodeData(node).node_and_token[0]) orelse return null;
                return switch (try self.optionalValue(optional) orelse return null) {
                    .absent => null,
                    .payload => |payload| payload,
                };
            },
            .bool_and, .bool_or => |tag| {
                const lhs, const rhs = handle.tree.nodeData(node).node_and_node;
                const lhs_value = try self.boolValue(try self.eval(handle, lhs) orelse return null) orelse return null;
                if (tag == .bool_and and !lhs_value) return Type.fromIP(self.analyser, .bool_type, .bool_false);
                if (tag == .bool_or and lhs_value) return Type.fromIP(self.analyser, .bool_type, .bool_true);
                const rhs_value = try self.eval(handle, rhs) orelse return null;
                _ = try self.boolValue(rhs_value) orelse return null;
                return rhs_value;
            },
            .merge_error_sets => {
                const lhs, const rhs = handle.tree.nodeData(node).node_and_node;
                const lhs_value = try self.eval(handle, lhs) orelse return null;
                const rhs_value = try self.eval(handle, rhs) orelse return null;
                return self.analyser.resolveComptimeMergedErrorSetType(lhs_value, rhs_value);
            },
            .error_union => {
                const lhs, const rhs = handle.tree.nodeData(node).node_and_node;
                const error_set = try self.eval(handle, lhs) orelse return null;
                const payload = try self.eval(handle, rhs) orelse return null;
                return self.analyser.resolveComptimeErrorUnionType(error_set, payload);
            },
            .optional_type => {
                const child_node = handle.tree.nodeData(node).node;
                const child = try self.eval(handle, child_node) orelse return null;
                return self.analyser.resolveComptimeOptionalType(child);
            },
            .array_type, .array_type_sentinel => {
                const array = handle.tree.fullArrayType(node).?;
                const usize_type = Type.fromIP(self.analyser, .type_type, .usize_type);
                const elem_count = try self.evaluateTypedExpression(
                    handle,
                    array.ast.elem_count,
                    usize_type,
                ) orelse return null;
                const elem_type = try self.eval(handle, array.ast.elem_type) orelse return null;
                const sentinel = if (array.ast.sentinel.unwrap()) |sentinel_node|
                    try self.evaluateTypedExpression(handle, sentinel_node, elem_type) orelse return null
                else
                    null;
                return self.analyser.resolveComptimeArrayTypeValue(elem_count, sentinel, elem_type);
            },
            .ptr_type_aligned,
            .ptr_type_sentinel,
            .ptr_type,
            .ptr_type_bit_range,
            => {
                const pointer = ast.fullPtrType(&handle.tree, node).?;
                const elem_type = try self.eval(handle, pointer.ast.child_type) orelse return null;
                const sentinel = if (pointer.ast.sentinel.unwrap()) |sentinel_node|
                    try self.evaluateTypedExpression(handle, sentinel_node, elem_type) orelse return null
                else
                    null;
                const address_space = if (pointer.ast.addrspace_node.unwrap()) |addrspace_node| address_space: {
                    const address_space_instance = try self.analyser.instanceStdBuiltinType("AddressSpace") orelse return null;
                    const address_space_type = try address_space_instance.typeOf(self.analyser);
                    break :address_space try self.evaluateTypedExpression(
                        handle,
                        addrspace_node,
                        address_space_type,
                    ) orelse return null;
                } else null;
                const alignment = if (pointer.ast.align_node.unwrap()) |align_node| alignment: {
                    const usize_type = Type.fromIP(self.analyser, .type_type, .usize_type);
                    break :alignment try self.evaluateTypedExpression(handle, align_node, usize_type) orelse return null;
                } else null;
                const bit_offset, const host_size = if (pointer.ast.bit_range_start.unwrap()) |bit_offset_node| bit_range: {
                    const u16_type = Type.fromIP(self.analyser, .type_type, .u16_type);
                    const bit_offset = try self.evaluateTypedExpression(handle, bit_offset_node, u16_type) orelse return null;
                    const host_size_node = pointer.ast.bit_range_end.unwrap() orelse return null;
                    const host_size = try self.evaluateTypedExpression(handle, host_size_node, u16_type) orelse return null;
                    break :bit_range .{ bit_offset, host_size };
                } else .{ null, null };
                return self.analyser.resolveComptimePointerTypeSyntax(
                    pointer.size,
                    pointer.const_token != null,
                    pointer.volatile_token != null,
                    pointer.allowzero_token != null,
                    sentinel,
                    address_space,
                    alignment,
                    bit_offset,
                    host_size,
                    elem_type,
                );
            },
            .mul,
            .div,
            .mod,
            .mul_wrap,
            .mul_sat,
            .add,
            .sub,
            .add_wrap,
            .sub_wrap,
            .add_sat,
            .sub_sat,
            .shl,
            .shl_sat,
            .shr,
            .bit_and,
            .bit_xor,
            .bit_or,
            => |tag| {
                const lhs, const rhs = handle.tree.nodeData(node).node_and_node;
                const lhs_value = if (tag == .add or tag == .sub)
                    try self.evalPreservingPointerIdentity(handle, lhs) orelse return null
                else
                    try self.eval(handle, lhs) orelse return null;
                const rhs_value = if (tag == .add or tag == .sub)
                    try self.evalPreservingPointerIdentity(handle, rhs) orelse return null
                else
                    try self.eval(handle, rhs) orelse return null;
                const options = try self.analyser.resolveComptimeBinaryOptions(
                    &handle.tree,
                    lhs,
                    rhs,
                    tag,
                    true,
                );
                return self.analyser.resolveComptimeBinaryValue(tag, lhs_value, rhs_value, options);
            },
            .equal_equal,
            .bang_equal,
            .less_than,
            .greater_than,
            .less_or_equal,
            .greater_or_equal,
            => |tag| {
                const lhs, const rhs = handle.tree.nodeData(node).node_and_node;
                const lhs_value = try self.evalPreservingPointerIdentity(handle, lhs) orelse return null;
                const rhs_value = try self.evalPreservingPointerIdentity(handle, rhs) orelse return null;
                return try self.analyser.resolveComptimeComparisonValue(tag, lhs_value, rhs_value) orelse
                    self.analyser.resolveTypeOfNode(.of(node, handle));
            },
            .bool_not, .bit_not, .negation, .negation_wrap => |tag| {
                const operand = try self.eval(handle, handle.tree.nodeData(node).node) orelse return null;
                return self.analyser.resolveComptimeUnaryValue(tag, operand);
            },
            .array_mult => {
                const operand_node, const multiplier_node = handle.tree.nodeData(node).node_and_node;
                const operand = try self.eval(handle, operand_node) orelse return null;
                const multiplier_value = try self.eval(handle, multiplier_node) orelse return null;
                const multiplier = self.analyser.ip.toInt(multiplier_value.ipIndex() orelse return null, u64) orelse return null;
                return self.analyser.resolveComptimeArrayMultValue(operand, multiplier);
            },
            .array_cat => {
                const lhs, const rhs = handle.tree.nodeData(node).node_and_node;
                const lhs_value = try self.eval(handle, lhs) orelse return null;
                const rhs_value = try self.eval(handle, rhs) orelse return null;
                return self.analyser.resolveComptimeArrayCatValue(lhs_value, rhs_value);
            },
            .field_access => {
                const base, const field_token = handle.tree.nodeData(node).node_and_token;
                const field_name = try self.analyser.identifierTokenName(&handle.tree, field_token) orelse return null;
                if (self.capture_call_receiver) {
                    const receiver = try self.captureOperand(handle, base, 0) orelse return null;
                    const result = try self.analyser.resolveComptimeFieldValue(receiver.value, field_name) orelse return null;
                    if (!receiver.value.is_type_val) {
                        self.pending_call_receiver = .{ .node = base, .value = receiver.value, .target = receiver.target };
                    }
                    return result;
                }
                if (!std.mem.eql(u8, field_name, "ptr") and !std.mem.eql(u8, field_name, "len") and
                    try self.isLocalReferenceExpression(handle, node, 0))
                {
                    const reference = try self.referenceForNode(handle, node) orelse return null;
                    const result = try self.readReference(reference) orelse return null;
                    return result;
                }
                const value = if (std.mem.eql(u8, field_name, "ptr") or std.mem.eql(u8, field_name, "len"))
                    try self.staticSequenceValue(handle, base) orelse try self.eval(handle, base) orelse return null
                else
                    try self.eval(handle, base) orelse return null;
                const result = try self.analyser.resolveComptimeFieldValue(value, field_name) orelse return null;
                return result;
            },
            .array_access => {
                const base, const index_node = handle.tree.nodeData(node).node_and_node;
                // Array indexing evaluates an lvalue's address before the
                // index, then loads its element after index side effects.
                // Only the selected child escapes, so the array stays owned.
                if (try self.cell(handle, base)) |storage| {
                    if (self.assignmentAggregateLength(try storage.value.typeOf(self.analyser)) != null) {
                        if (!self.tick()) return null;
                        const index = switch (try self.integerValue(handle, index_node) orelse return null) {
                            .known => |known| known,
                            .unknown => null,
                        };
                        if (index) |i| if (std.math.cast(usize, i)) |element_index| storage.freezePath(&.{.{ .index = element_index }});
                        return self.analyser.resolveBracketAccessType(storage.value, .{ .single = index });
                    }
                }
                if (try self.isLocalReferenceExpression(handle, node, 0)) {
                    const reference = try self.referenceForNode(handle, node) orelse return null;
                    return self.readReference(reference);
                }
                const operand = try self.captureOperand(handle, base, 0) orelse return null;
                var value = operand.value;
                const value_type = if (value.data == .comptime_value)
                    try value.data.comptime_value.ty.instanceUnchecked(self.analyser)
                else
                    value;
                if (value_type.pointerSize(self.analyser) == .many or
                    value_type.pointerSize(self.analyser) == .slice)
                {
                    if (try Value.sequenceAlloc(self.analyser, value)) |sequence| {
                        value = try Value.create(
                            self.analyser,
                            try value.typeOf(self.analyser),
                            .{ .sequence = sequence },
                        );
                    }
                }
                const index = switch (try self.integerValue(handle, index_node) orelse return null) {
                    .known => |known| known,
                    .unknown => null,
                };
                if (self.assignmentAggregateLength(try value.typeOf(self.analyser)) != null) {
                    if (operand.target) |target| if (target == .reference) {
                        value = try self.readReference(target.reference) orelse return null;
                    };
                }
                return self.analyser.resolveBracketAccessType(value, .{ .single = index });
            },
            .slice, .slice_open, .slice_sentinel => {
                const slice = handle.tree.fullSlice(node).?;
                const value = try self.staticSequenceValue(handle, slice.ast.sliced) orelse
                    try self.eval(handle, slice.ast.sliced) orelse return null;
                const start_value = try self.integerValue(handle, slice.ast.start) orelse return null;
                const end = if (slice.ast.end.unwrap()) |end_node|
                    try self.integerValue(handle, end_node) orelse return null
                else
                    null;
                const sentinel = if (slice.ast.sentinel.unwrap()) |sentinel_node|
                    (try self.eval(handle, sentinel_node) orelse return null).ipIndex() orelse return null
                else
                    .none;
                const access: Analyser.BracketAccess = if (end) |end_value|
                    .{ .range = .{
                        .bounds = if (start_value == .known and end_value == .known)
                            .{ start_value.known, end_value.known }
                        else
                            null,
                        .sentinel = sentinel,
                    } }
                else
                    .{ .open = .{
                        .start = switch (start_value) {
                            .known => |known| known,
                            .unknown => null,
                        },
                        .sentinel = sentinel,
                    } };
                return self.analyser.resolveBracketAccessType(value, access);
            },
            .deref => {
                const pointer = try self.eval(handle, handle.tree.nodeData(node).node) orelse return null;
                if (pointer.data == .comptime_value and pointer.data.comptime_value.data == .reference)
                    return self.readReference(pointer.data.comptime_value.data.reference);
                return self.analyser.resolveDerefType(pointer);
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const name = handle.tree.tokenSlice(handle.tree.nodeMainToken(node));
                if (std.mem.eql(u8, name, "@inComptime")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 0) return null;
                    return Type.fromIP(self.analyser, .bool_type, .bool_true);
                }
                const qualifier_cast: ?Type.PointerQualifierCast = if (std.mem.eql(u8, name, "@constCast"))
                    .discard_const
                else if (std.mem.eql(u8, name, "@volatileCast"))
                    .discard_volatile
                else
                    null;
                const is_align_cast = std.mem.eql(u8, name, "@alignCast");
                if (qualifier_cast != null or is_align_cast) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const operand = try self.eval(handle, params[0]) orelse return null;
                    const destination = if (qualifier_cast) |kind| destination: {
                        const source_type = try operand.typeOf(self.analyser);
                        break :destination try source_type.qualifierCastType(self.analyser, kind) orelse return null;
                    } else try (try self.analyser.resolveTypeOfNode(.of(node, handle)) orelse return null).typeOf(self.analyser);
                    return self.pointerCastValue(
                        destination,
                        operand,
                        qualifier_cast orelse .increase_alignment,
                    );
                }
                if (std.mem.eql(u8, name, "@as")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    return self.evaluateAs(handle, params);
                }
                if (std.mem.eql(u8, name, "@intFromEnum")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const operand = try self.eval(handle, params[0]) orelse return null;
                    return self.analyser.resolveComptimeIntFromEnumValue(operand);
                }
                if (std.mem.eql(u8, name, "@intFromBool")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const operand = try self.eval(handle, params[0]) orelse return null;
                    return self.analyser.resolveComptimeIntFromBoolValue(operand);
                }
                if (std.mem.eql(u8, name, "@intFromError")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const operand = try self.eval(handle, params[0]) orelse return null;
                    return resolveIntFromErrorValue(self.analyser, operand);
                }
                if (std.mem.eql(u8, name, "@errorFromInt")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const operand = try self.eval(handle, params[0]) orelse return null;
                    const error_int_type = Type.fromIP(self.analyser, .type_type, .u16_type);
                    const code = try self.coerce(error_int_type, operand) orelse return null;
                    return resolveErrorFromIntValue(self.analyser, code);
                }
                if (std.mem.eql(u8, name, "@intFromPtr")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const operand = try self.evalPreservingPointerIdentity(handle, params[0]) orelse return null;
                    const operand_type = try operand.typeOf(self.analyser);
                    const pointer_info = try operand_type.numericPointerInfo(self.analyser) orelse return null;
                    const numeric_address: u64 = if (pointer_info.is_optional) switch (try self.optionalValue(operand) orelse return null) {
                        .absent => 0,
                        .payload => |payload| if (payload.data == .comptime_value and
                            payload.data.comptime_value.data == .numeric_pointer)
                            payload.data.comptime_value.data.numeric_pointer
                        else
                            return null,
                    } else if (operand.data == .comptime_value and operand.data.comptime_value.data == .numeric_pointer)
                        operand.data.comptime_value.data.numeric_pointer
                    else
                        return null;
                    return Type.fromIP(self.analyser, .usize_type, try self.analyser.ip.get(.{
                        .int_u64_value = .{ .ty = .usize_type, .int = numeric_address },
                    }));
                }
                if (std.mem.eql(u8, name, "@tagName")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const operand = try self.eval(handle, params[0]) orelse return null;
                    return self.analyser.resolveComptimeTagNameValue(operand);
                }
                if (std.mem.eql(u8, name, "@errorName")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const operand = try self.eval(handle, params[0]) orelse return null;
                    return self.analyser.resolveComptimeErrorNameValue(operand);
                }
                if (std.mem.eql(u8, name, "@typeName")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const operand = try self.eval(handle, params[0]) orelse return null;
                    return self.analyser.resolveComptimeTypeNameValue(operand);
                }
                if (std.mem.eql(u8, name, "@typeInfo")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const operand = try self.eval(handle, params[0]) orelse return null;
                    return self.analyser.resolveComptimeTypeInfoValue(operand);
                }
                if (std.mem.eql(u8, name, "@src")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 0) return null;
                    return self.analyser.resolveComptimeSourceLocationValue(handle, node);
                }
                if (std.mem.eql(u8, name, "@call")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 3) return null;
                    const modifier = try self.callModifier(handle, params[0]) orelse return null;
                    switch (modifier) {
                        .auto, .no_suspend, .always_tail, .always_inline, .compile_time => {},
                        .never_tail, .never_inline => return null,
                    }
                    const callable = try self.eval(handle, params[1]) orelse return null;
                    const arguments = try self.callArgumentValues(
                        handle,
                        params[2],
                        try self.eval(handle, params[2]) orelse return null,
                    ) orelse
                        return null;
                    return switch (try self.invokeFunction(handle, callable, .{ .values = arguments })) {
                        .next => Type.fromIP(self.analyser, .void_type, .void_value),
                        .returned => |result| result.value,
                        else => null,
                    };
                }
                if (std.mem.eql(u8, name, "@min") or std.mem.eql(u8, name, "@max")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len < 2) return null;
                    const operands = try self.analyser.arena.alloc(Type, params.len);
                    for (params, operands) |param, *operand| {
                        operand.* = try self.eval(handle, param) orelse return null;
                    }
                    const kind: Analyser.ComptimeMinMaxKind = if (std.mem.eql(u8, name, "@min")) .min else .max;
                    return self.analyser.resolveComptimeMinMaxValue(operands, kind);
                }
                if (std.mem.eql(u8, name, "@abs")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const operand = try self.eval(handle, params[0]) orelse return null;
                    return self.analyser.resolveComptimeAbsValue(operand);
                }
                if (std.mem.eql(u8, name, "@reduce")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 2) return null;
                    const operation_instance = try self.analyser.instanceStdBuiltinType("ReduceOp") orelse return null;
                    const operation_type = try operation_instance.typeOf(self.analyser);
                    const operation_value = try self.evaluateTypedExpression(handle, params[0], operation_type) orelse return null;
                    if (operation_value.data != .enum_value) return null;
                    const operation = std.meta.stringToEnum(
                        std.builtin.ReduceOp,
                        operation_value.data.enum_value.tag,
                    ) orelse return null;
                    const operand = try self.eval(handle, params[1]) orelse return null;
                    return self.analyser.resolveComptimeReduceValue(operation, operand);
                }
                if (std.mem.eql(u8, name, "@mulAdd")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 4) return null;
                    const result_type = try self.eval(handle, params[0]) orelse return null;
                    const a = try self.eval(handle, params[1]) orelse return null;
                    const b = try self.eval(handle, params[2]) orelse return null;
                    const c = try self.eval(handle, params[3]) orelse return null;
                    return self.analyser.resolveComptimeMulAddValue(result_type, a, b, c);
                }
                if (std.mem.eql(u8, name, "@unionInit")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    return self.evaluateUnionInit(handle, params);
                }
                if (std.mem.eql(u8, name, "@Vector")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 2) return null;
                    const len_value = try self.eval(handle, params[0]) orelse return null;
                    const len = self.analyser.ip.toInt(len_value.ipIndex() orelse return null, u32) orelse return null;
                    const child_type = try self.eval(handle, params[1]) orelse return null;
                    return self.analyser.resolveComptimeVectorType(len, child_type);
                }
                if (std.mem.eql(u8, name, "@Int")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 2) return null;
                    const signedness_instance = try self.analyser.instanceStdBuiltinType("Signedness") orelse return null;
                    const signedness_type = try signedness_instance.typeOf(self.analyser);
                    const signedness_value = try self.evaluateTypedExpression(handle, params[0], signedness_type) orelse return null;
                    if (signedness_value.data != .enum_value) return null;
                    const signedness = std.meta.stringToEnum(
                        std.builtin.Signedness,
                        signedness_value.data.enum_value.tag,
                    ) orelse return null;
                    const bits_value = try self.evaluateTypedExpression(handle, params[1], Type.fromIP(self.analyser, .type_type, .u16_type)) orelse return null;
                    const bits = self.analyser.ip.toInt(bits_value.ipIndex() orelse return null, u16) orelse return null;
                    return Type.fromIP(self.analyser, .type_type, try self.analyser.ip.get(.{ .int_type = .{
                        .signedness = signedness,
                        .bits = bits,
                    } }));
                }
                if (std.mem.eql(u8, name, "@Pointer")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 4) return null;
                    const size_instance = try self.analyser.instanceStdBuiltinType("Type.Pointer.Size") orelse return null;
                    const size_type = try size_instance.typeOf(self.analyser);
                    const size = try self.evaluateTypedExpression(handle, params[0], size_type) orelse return null;
                    const attributes_instance = try self.analyser.instanceStdBuiltinType("Type.Pointer.Attributes") orelse return null;
                    const attributes_type = try attributes_instance.typeOf(self.analyser);
                    const attributes = try self.evaluateTypedExpression(handle, params[1], attributes_type) orelse return null;
                    const child = try self.eval(handle, params[2]) orelse return null;
                    if (!child.is_type_val) return null;
                    const sentinel_type = try self.analyser.resolveComptimeOptionalType(child) orelse return null;
                    const sentinel = try self.evaluateTypedExpression(handle, params[3], sentinel_type) orelse return null;
                    return self.analyser.resolveComptimePointerTypeValue(size, attributes, child, sentinel);
                }
                if (std.mem.eql(u8, name, "@Fn")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 4) return null;
                    const parameter_values = try self.eval(handle, params[0]) orelse return null;
                    const parameter_tuple = try self.analyser.resolveComptimeTupleTypeValue(parameter_values) orelse return null;
                    const parameter_count = self.analyser.tupleFieldCount(parameter_tuple) orelse return null;
                    const parameter_attributes_type = try self.analyser.comptimeFnParameterAttributesType(parameter_count) orelse return null;
                    const parameter_attributes = try self.evaluateTypedExpression(
                        handle,
                        params[1],
                        parameter_attributes_type,
                    ) orelse return null;
                    const return_type = try self.eval(handle, params[2]) orelse return null;
                    const attributes_instance = try self.analyser.instanceStdBuiltinType("Type.Fn.Attributes") orelse return null;
                    const attributes_type = try attributes_instance.typeOf(self.analyser);
                    const attributes = try self.evaluateTypedExpression(handle, params[3], attributes_type) orelse return null;
                    if (try self.analyser.resolveComptimeFnTypeValue(
                        .of(node, handle),
                        self.container_type,
                        parameter_values,
                        parameter_attributes,
                        return_type,
                        attributes,
                    )) |function_type| return function_type;
                    for (params) |param| if (nodeNeedsEvaluation(&handle.tree, param, param, 0)) return null;
                    return self.analyser.resolveTypeOfNode(.of(node, handle));
                }
                if (std.mem.eql(u8, name, "@Enum")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 4) return null;
                    const tag_type = try self.eval(handle, params[0]) orelse return null;
                    const mode_instance = try self.analyser.instanceStdBuiltinType("Type.Enum.Mode") orelse return null;
                    const mode_type = try mode_instance.typeOf(self.analyser);
                    const mode = try self.evaluateTypedExpression(handle, params[1], mode_type) orelse return null;
                    const names = try self.eval(handle, params[2]) orelse return null;
                    const names_sequence = try Value.sequenceAlloc(self.analyser, names) orelse return null;
                    const values_type = try self.analyser.comptimeEnumFieldValuesType(tag_type, names_sequence.len) orelse return null;
                    const values = try self.evaluateTypedExpression(handle, params[3], values_type) orelse return null;
                    return self.analyser.resolveComptimeEnumTypeValue(.of(node, handle), tag_type, mode, names, values);
                }
                if (std.mem.eql(u8, name, "@Struct")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 5) return null;
                    const layout_instance = try self.analyser.instanceStdBuiltinType("Type.ContainerLayout") orelse return null;
                    const layout_type = try layout_instance.typeOf(self.analyser);
                    const layout = try self.evaluateTypedExpression(handle, params[0], layout_type) orelse return null;
                    const backing_type = try self.eval(handle, params[1]) orelse return null;
                    const names = try self.eval(handle, params[2]) orelse return null;
                    const names_sequence = try Value.sequenceAlloc(self.analyser, names) orelse return null;
                    const field_array_types = try self.analyser.comptimeStructFieldArrayTypes(names_sequence.len) orelse return null;
                    const field_types = try self.evaluateTypedExpression(
                        handle,
                        params[3],
                        field_array_types.field_types,
                    ) orelse return null;
                    const attributes = try self.evaluateTypedExpression(
                        handle,
                        params[4],
                        field_array_types.attributes,
                    ) orelse return null;
                    if (try self.analyser.resolveComptimeStructTypeValue(
                        .of(node, handle),
                        layout,
                        backing_type,
                        names,
                        field_types,
                        attributes,
                    )) |struct_type| return struct_type;
                    for (params) |param| if (nodeNeedsEvaluation(&handle.tree, param, param, 0)) return null;
                    return self.analyser.resolveTypeOfNode(.of(node, handle));
                }
                if (std.mem.eql(u8, name, "@Union")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 5) return null;
                    // An `undefined` tag type selects an untagged union but has
                    // no evaluable value. Only its `type` result is known.
                    const tag_expression = unwrapGroupedSource(&handle.tree, params[1]);
                    if (handle.tree.nodeTag(tag_expression) == .identifier and
                        std.mem.eql(u8, handle.tree.tokenSlice(handle.tree.nodeMainToken(tag_expression)), "undefined"))
                    {
                        for (params) |param| if (nodeNeedsEvaluation(&handle.tree, param, param, 0)) return null;
                        return Type.unknown_type;
                    }
                    const layout_instance = try self.analyser.instanceStdBuiltinType("Type.ContainerLayout") orelse return null;
                    const layout_type = try layout_instance.typeOf(self.analyser);
                    const layout = try self.evaluateTypedExpression(handle, params[0], layout_type) orelse return null;
                    const argument_type = try self.eval(handle, params[1]) orelse return null;
                    const names = try self.eval(handle, params[2]) orelse return null;
                    const names_sequence = try Value.sequenceAlloc(self.analyser, names) orelse return null;
                    const field_array_types = try self.analyser.comptimeUnionFieldArrayTypes(names_sequence.len) orelse return null;
                    const field_types = try self.evaluateTypedExpression(
                        handle,
                        params[3],
                        field_array_types.field_types,
                    ) orelse return null;
                    const attributes = try self.evaluateTypedExpression(
                        handle,
                        params[4],
                        field_array_types.attributes,
                    ) orelse return null;
                    return self.analyser.resolveComptimeUnionTypeValue(
                        .of(node, handle),
                        layout,
                        argument_type,
                        names,
                        field_types,
                        attributes,
                    );
                }
                if (std.mem.eql(u8, name, "@Tuple")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const fields = try self.eval(handle, params[0]) orelse return null;
                    return self.analyser.resolveComptimeTupleTypeValue(fields);
                }
                if (std.mem.eql(u8, name, "@import")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const import_path = try self.eval(handle, params[0]) orelse return null;
                    if (import_path.data != .string_value) return null;
                    return self.analyser.resolveComptimeImportValue(
                        handle,
                        import_path.data.string_value.bytes,
                    );
                }
                if (std.mem.eql(u8, name, "@embedFile")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const path = try self.eval(handle, params[0]) orelse return null;
                    if (path.data != .string_value) return null;
                    return self.analyser.resolveComptimeEmbedFileValue(handle, path.data.string_value.bytes);
                }
                if (std.mem.eql(u8, name, "@setEvalBranchQuota")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const quota = try self.eval(handle, params[0]) orelse return null;
                    const requested = self.analyser.ip.toInt(quota.ipIndex() orelse return null, u32) orelse return null;
                    self.budget.raiseQuota(requested);
                    return Type.fromIP(self.analyser, .void_type, .void_value);
                }
                if (std.mem.eql(u8, name, "@setRuntimeSafety")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const enabled = try self.eval(handle, params[0]) orelse return null;
                    self.runtime_safety = try self.boolValue(enabled) orelse return null;
                    return Type.fromIP(self.analyser, .void_type, .void_value);
                }
                if (std.mem.eql(u8, name, "@branchHint")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const hint_instance = try self.analyser.instanceStdBuiltinType("BranchHint") orelse return null;
                    const hint_type = try hint_instance.typeOf(self.analyser);
                    const hint = try self.evaluateTypedExpression(handle, params[0], hint_type) orelse return null;
                    if (hint.data != .enum_value or
                        std.meta.stringToEnum(std.builtin.BranchHint, hint.data.enum_value.tag) == null) return null;
                    return Type.fromIP(self.analyser, .void_type, .void_value);
                }
                if (std.mem.eql(u8, name, "@setFloatMode")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const mode_instance = try self.analyser.instanceStdBuiltinType("FloatMode") orelse return null;
                    const mode_type = try mode_instance.typeOf(self.analyser);
                    const mode = try self.evaluateTypedExpression(handle, params[0], mode_type) orelse return null;
                    if (mode.data != .enum_value or !std.mem.eql(u8, mode.data.enum_value.tag, "strict")) return null;
                    return Type.fromIP(self.analyser, .void_type, .void_value);
                }
                if (std.mem.eql(u8, name, "@breakpoint") or
                    std.mem.eql(u8, name, "@disableInstrumentation") or
                    std.mem.eql(u8, name, "@disableIntrinsics"))
                {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 0) return null;
                    return Type.fromIP(self.analyser, .void_type, .void_value);
                }
                if (std.mem.eql(u8, name, "@prefetch")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 2) return null;
                    const pointer = try self.eval(handle, params[0]) orelse return null;
                    const pointer_type = try pointer.typeOf(self.analyser);
                    const unwrapped_type = self.optionalPayloadType(pointer_type) orelse pointer_type;
                    const pointer_instance = try unwrapped_type.instanceTypeVal(self.analyser) orelse return null;
                    if (pointer_instance.pointerSize(self.analyser) == null) return null;

                    const options_instance = try self.analyser.instanceStdBuiltinType("PrefetchOptions") orelse return null;
                    const options_type = try options_instance.typeOf(self.analyser);
                    const options = try self.evaluateTypedExpression(handle, params[1], options_type) orelse return null;
                    if (!Value.isKnown(options, self.analyser, 0)) return null;
                    return Type.fromIP(self.analyser, .void_type, .void_value);
                }
                if (std.mem.eql(u8, name, "@atomicLoad")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 3) return null;
                    const element_type = try self.eval(handle, params[0]) orelse return null;
                    if (!try self.supportsAtomicValue(element_type, true, true)) return null;
                    const pointer = try self.evalAtomicPointer(handle, params[1]) orelse return null;
                    if (!try (try pointer.typeOf(self.analyser)).isPlainSinglePointerTo(
                        self.analyser,
                        element_type,
                        false,
                    )) return null;
                    const order = try self.atomicOrder(handle, params[2]) orelse return null;
                    if (order == .release or order == .acq_rel) return null;
                    return switch (pointer.data) {
                        .comptime_value => |comptime_value| switch (comptime_value.data) {
                            .reference => |reference| if (try self.supportsAtomicReference(reference, element_type))
                                self.readReference(reference)
                            else
                                null,
                            .pointee => |pointee| if (try self.supportsAtomicPointee(pointee, element_type))
                                pointee.value
                            else
                                null,
                            else => null,
                        },
                        else => null,
                    };
                }
                if (std.mem.eql(u8, name, "@atomicStore")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 4) return null;
                    const element_type = try self.eval(handle, params[0]) orelse return null;
                    if (!try self.supportsAtomicValue(element_type, true, true)) return null;
                    const pointer = try self.evalPreservingPointerIdentity(handle, params[1]) orelse return null;
                    if (pointer.data != .comptime_value or
                        pointer.data.comptime_value.data != .reference or
                        !try (try pointer.typeOf(self.analyser)).isPlainSinglePointerTo(
                            self.analyser,
                            element_type,
                            true,
                        ) or
                        !try self.supportsAtomicReference(
                            pointer.data.comptime_value.data.reference,
                            element_type,
                        )) return null;
                    const value = try self.evaluateTypedExpression(handle, params[2], element_type) orelse return null;
                    const order = try self.atomicOrder(handle, params[3]) orelse return null;
                    if (order == .acquire or order == .acq_rel) return null;
                    if (!try self.writeReference(
                        handle,
                        pointer.data.comptime_value.data.reference,
                        value,
                        params[2],
                    )) return null;
                    return Type.fromIP(self.analyser, .void_type, .void_value);
                }
                if (std.mem.eql(u8, name, "@atomicRmw")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 5) return null;
                    const element_type = try self.eval(handle, params[0]) orelse return null;
                    if (!try self.supportsAtomicValue(element_type, true, true)) return null;
                    const pointer = try self.evalPreservingPointerIdentity(handle, params[1]) orelse return null;
                    if (pointer.data != .comptime_value or
                        pointer.data.comptime_value.data != .reference or
                        !try (try pointer.typeOf(self.analyser)).isPlainSinglePointerTo(
                            self.analyser,
                            element_type,
                            true,
                        ) or
                        !try self.supportsAtomicReference(
                            pointer.data.comptime_value.data.reference,
                            element_type,
                        )) return null;
                    const operation = try self.atomicRmwOperation(handle, params[2]) orelse return null;
                    const value = try self.evaluateTypedExpression(handle, params[3], element_type) orelse return null;
                    const order = try self.atomicOrder(handle, params[4]) orelse return null;
                    if (order == .unordered) return null;
                    const reference = pointer.data.comptime_value.data.reference;
                    const previous = try self.readReference(reference) orelse return null;
                    const updated = try self.atomicRmwValue(element_type, operation, previous, value) orelse return null;
                    if (!try self.writeReference(handle, reference, updated, null)) return null;
                    return previous;
                }
                if (std.mem.eql(u8, name, "@cmpxchgStrong") or std.mem.eql(u8, name, "@cmpxchgWeak")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 6) return null;
                    const element_type = try self.eval(handle, params[0]) orelse return null;
                    if (!try self.supportsAtomicValue(element_type, false, true)) return null;
                    const pointer = try self.evalPreservingPointerIdentity(handle, params[1]) orelse return null;
                    if (pointer.data != .comptime_value or
                        pointer.data.comptime_value.data != .reference or
                        !try (try pointer.typeOf(self.analyser)).isPlainSinglePointerTo(
                            self.analyser,
                            element_type,
                            true,
                        ) or
                        !try self.supportsAtomicReference(
                            pointer.data.comptime_value.data.reference,
                            element_type,
                        )) return null;
                    const expected = try self.evaluateTypedExpression(handle, params[2], element_type) orelse return null;
                    const replacement = try self.evaluateTypedExpression(handle, params[3], element_type) orelse return null;
                    if (!Value.isKnown(expected, self.analyser, 0) or
                        !Value.isKnown(replacement, self.analyser, 0)) return null;
                    const success_order = try self.atomicOrder(handle, params[4]) orelse return null;
                    const failure_order = try self.atomicOrder(handle, params[5]) orelse return null;
                    if (@intFromEnum(success_order) < @intFromEnum(std.builtin.AtomicOrder.monotonic) or
                        @intFromEnum(failure_order) < @intFromEnum(std.builtin.AtomicOrder.monotonic) or
                        @intFromEnum(failure_order) > @intFromEnum(success_order) or
                        failure_order == .release or failure_order == .acq_rel) return null;

                    const reference = pointer.data.comptime_value.data.reference;
                    const current = try self.readReference(reference) orelse return null;
                    if (!Value.isKnown(current, self.analyser, 0)) return null;
                    const matched = if (element_type.isAtomicPackedStructType(self.analyser))
                        current.eql(expected)
                    else matched: {
                        const equality = try self.analyser.resolveComptimeComparisonValue(
                            .equal_equal,
                            current,
                            expected,
                        ) orelse return null;
                        break :matched try self.boolValue(equality) orelse return null;
                    };
                    const result_instance = try self.analyser.resolveTypeOfNode(.of(node, handle)) orelse return null;
                    const result_type = try result_instance.typeOf(self.analyser);
                    if (matched and !try self.writeReference(handle, reference, replacement, params[3])) return null;
                    return @as(?Type, try Value.create(
                        self.analyser,
                        result_type,
                        .{ .optional = if (matched) null else current },
                    ));
                }
                if (std.mem.eql(u8, name, "@memset")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 2) return null;
                    const destination_node = unwrapGroupedSource(&handle.tree, params[0]);
                    const region = try self.fixedArrayRegion(handle, destination_node, true) orelse return null;
                    const element = try self.evaluateTypedExpression(handle, params[1], region.element_type) orelse return null;
                    const current_items = try self.arraySliceRegionItems(region) orelse return null;
                    const items = try self.analyser.arena.dupe(Type, current_items);
                    @memset(items[region.start..region.end], element);
                    const updated = try Value.create(self.analyser, region.array_type, .{ .array = items });
                    const reference = switch (region.target) {
                        .reference => |reference| reference,
                        .pointee => return null,
                    };
                    if (!try self.writeReference(handle, reference, updated, null)) return null;
                    return Type.fromIP(self.analyser, .void_type, .void_value);
                }
                if (std.mem.eql(u8, name, "@memcpy") or std.mem.eql(u8, name, "@memmove")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 2) return null;
                    const destination_node = unwrapGroupedSource(&handle.tree, params[0]);
                    const source_node = unwrapGroupedSource(&handle.tree, params[1]);
                    const destination_operand = try self.fixedArrayCopyOperand(handle, destination_node, true) orelse return null;
                    const source_operand = try self.fixedArrayCopyOperand(handle, source_node, false) orelse return null;
                    const copy_len = if (destination_operand.provided_len) |destination_len|
                        if (source_operand.provided_len) |source_len|
                            if (destination_len == source_len) destination_len else return null
                        else
                            destination_len
                    else
                        source_operand.provided_len orelse return null;
                    const destination = self.arrayCopyRegion(destination_operand, copy_len) orelse return null;
                    const source = self.arrayCopyRegion(source_operand, copy_len) orelse return null;
                    if (!destination.element_type.eql(source.element_type) or
                        copy_len > self.budget.steps) return null;
                    if (copy_len == 0 or
                        !(destination.element_type.hasRuntimeBits(self.analyser) orelse return null))
                        return Type.fromIP(self.analyser, .void_type, .void_value);
                    if (std.mem.eql(u8, name, "@memcpy") and
                        !(self.arraySliceRegionsDisjoint(destination, source) orelse return null)) return null;
                    const source_current = try self.arraySliceRegionItems(source) orelse return null;
                    const source_items = try self.analyser.arena.dupe(Type, source_current[source.start..source.end]);
                    const destination_current = try self.arraySliceRegionItems(destination) orelse return null;
                    const items = try self.analyser.arena.dupe(Type, destination_current);
                    @memcpy(items[destination.start..destination.end], source_items);
                    const updated = try Value.create(self.analyser, destination.array_type, .{ .array = items });
                    const reference = switch (destination.target) {
                        .reference => |reference| reference,
                        .pointee => return null,
                    };
                    if (!try self.writeReference(handle, reference, updated, null)) return null;
                    return Type.fromIP(self.analyser, .void_type, .void_value);
                }
                if (std.mem.eql(u8, name, "@compileLog")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    for (params) |param| _ = try self.eval(handle, param) orelse return null;
                    return Type.fromIP(self.analyser, .void_type, .void_value);
                }
                if (std.mem.eql(u8, name, "@select")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 4) return null;
                    const element_type = try self.eval(handle, params[0]) orelse return null;
                    const predicate = try self.eval(handle, params[1]) orelse return null;
                    const lhs = try self.eval(handle, params[2]) orelse return null;
                    const rhs = try self.eval(handle, params[3]) orelse return null;
                    return self.analyser.resolveComptimeSelectValue(element_type, predicate, lhs, rhs);
                }
                if (std.mem.eql(u8, name, "@shuffle")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 4) return null;
                    const element_type = try self.eval(handle, params[0]) orelse return null;
                    const lhs = try self.eval(handle, params[1]) orelse return null;
                    const rhs = try self.eval(handle, params[2]) orelse return null;
                    const mask = try self.eval(handle, params[3]) orelse return null;
                    return self.analyser.resolveComptimeShuffleValue(element_type, lhs, rhs, mask);
                }
                if (floatUnaryKind(name)) |kind| {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const operand = try self.eval(handle, params[0]) orelse return null;
                    return self.analyser.resolveComptimeFloatUnaryValue(operand, kind);
                }
                if (std.mem.eql(u8, name, "@hasField") or std.mem.eql(u8, name, "@hasDecl")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 2) return null;
                    const container_type = try self.eval(handle, params[0]) orelse return null;
                    const name_value = try self.eval(handle, params[1]) orelse return null;
                    if (name_value.data != .string_value) return null;
                    const kind: Analyser.ComptimeMemberKind = if (std.mem.eql(u8, name, "@hasField"))
                        .field
                    else
                        .declaration;
                    return self.analyser.resolveComptimeMemberPresenceValue(
                        container_type,
                        name_value.data.string_value.bytes,
                        kind,
                    );
                }
                if (std.mem.eql(u8, name, "@field") or std.mem.eql(u8, name, "@FieldType")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 2) return null;
                    if (std.mem.eql(u8, name, "@field")) {
                        const captured = try self.captureOperand(handle, node, 0) orelse return null;
                        return captured.value;
                    }
                    const container = try self.eval(handle, params[0]) orelse return null;
                    const name_value = try self.eval(handle, params[1]) orelse return null;
                    if (name_value.data != .string_value) return null;
                    const field_name = name_value.data.string_value.bytes;
                    return self.analyser.resolveComptimeFieldTypeValue(container, field_name);
                }
                if (std.mem.eql(u8, name, "@clz") or
                    std.mem.eql(u8, name, "@ctz") or
                    std.mem.eql(u8, name, "@popCount"))
                {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const operand = try self.eval(handle, params[0]) orelse return null;
                    const kind: Analyser.ComptimeBitCountKind = if (std.mem.eql(u8, name, "@clz"))
                        .clz
                    else if (std.mem.eql(u8, name, "@ctz"))
                        .ctz
                    else
                        .pop_count;
                    return self.analyser.resolveComptimeBitCountValue(operand, kind);
                }
                if (std.mem.eql(u8, name, "@bitReverse") or std.mem.eql(u8, name, "@byteSwap")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const operand = try self.eval(handle, params[0]) orelse return null;
                    const kind: Analyser.ComptimeBitPermutationKind = if (std.mem.eql(u8, name, "@bitReverse"))
                        .bit_reverse
                    else
                        .byte_swap;
                    return self.analyser.resolveComptimeBitPermutationValue(operand, kind);
                }
                if (std.mem.eql(u8, name, "@shlExact") or std.mem.eql(u8, name, "@shrExact")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 2) return null;
                    const operand = try self.eval(handle, params[0]) orelse return null;
                    const shift_operand = try self.eval(handle, params[1]) orelse return null;
                    const kind: Analyser.ComptimeExactShiftKind = if (std.mem.eql(u8, name, "@shlExact"))
                        .shl_exact
                    else
                        .shr_exact;
                    return self.analyser.resolveComptimeExactShiftValue(operand, shift_operand, kind);
                }
                if (std.mem.eql(u8, name, "@addWithOverflow") or
                    std.mem.eql(u8, name, "@subWithOverflow") or
                    std.mem.eql(u8, name, "@mulWithOverflow") or
                    std.mem.eql(u8, name, "@shlWithOverflow"))
                {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 2) return null;
                    const lhs = try self.eval(handle, params[0]) orelse return null;
                    const rhs = try self.eval(handle, params[1]) orelse return null;
                    const kind: Analyser.ComptimeOverflowKind = if (std.mem.eql(u8, name, "@addWithOverflow"))
                        .add
                    else if (std.mem.eql(u8, name, "@subWithOverflow"))
                        .sub
                    else if (std.mem.eql(u8, name, "@mulWithOverflow"))
                        .mul
                    else
                        .shl;
                    const options = try self.analyser.resolveComptimeOverflowOptions(
                        &handle.tree,
                        params[0],
                        params[1],
                        kind,
                        true,
                    );
                    return self.analyser.resolveComptimeOverflowValue(lhs, rhs, kind, options);
                }
                if (std.mem.eql(u8, name, "@divTrunc") or
                    std.mem.eql(u8, name, "@divFloor") or
                    std.mem.eql(u8, name, "@divExact") or
                    std.mem.eql(u8, name, "@mod") or
                    std.mem.eql(u8, name, "@rem"))
                {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 2) return null;
                    const lhs = try self.eval(handle, params[0]) orelse return null;
                    const rhs = try self.eval(handle, params[1]) orelse return null;
                    const kind: Analyser.ComptimeDivisionKind = if (std.mem.eql(u8, name, "@divTrunc"))
                        .div_trunc
                    else if (std.mem.eql(u8, name, "@divFloor"))
                        .div_floor
                    else if (std.mem.eql(u8, name, "@divExact"))
                        .div_exact
                    else if (std.mem.eql(u8, name, "@mod"))
                        .mod
                    else
                        .rem;
                    if (try self.analyser.resolveComptimeDivisionValue(lhs, rhs, kind)) |value| return value;
                }
                if (std.mem.eql(u8, name, "@sizeOf") or
                    std.mem.eql(u8, name, "@bitSizeOf") or
                    std.mem.eql(u8, name, "@alignOf"))
                {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 1) return null;
                    const operand = try self.eval(handle, params[0]) orelse return null;
                    const kind: Analyser.ComptimeTypeSizeKind = if (std.mem.eql(u8, name, "@sizeOf"))
                        .byte_size
                    else if (std.mem.eql(u8, name, "@bitSizeOf"))
                        .bit_size
                    else
                        .alignment;
                    return self.analyser.resolveComptimeTypeSizeValue(operand, kind);
                }
                if (std.mem.eql(u8, name, "@bitOffsetOf") or std.mem.eql(u8, name, "@offsetOf")) {
                    var buffer: [2]Ast.Node.Index = undefined;
                    const params = handle.tree.builtinCallParams(&buffer, node).?;
                    if (params.len != 2) return null;
                    const container_type = try self.eval(handle, params[0]) orelse return null;
                    const name_value = try self.eval(handle, params[1]) orelse return null;
                    if (name_value.data != .string_value) return null;
                    const kind: Analyser.ComptimeFieldOffsetKind = if (std.mem.eql(u8, name, "@bitOffsetOf"))
                        .bit_offset
                    else
                        .byte_offset;
                    return self.analyser.resolveComptimeFieldOffsetValue(
                        container_type,
                        name_value.data.string_value.bytes,
                        kind,
                    );
                }
            },
            .call, .call_comma, .call_one, .call_one_comma => {
                if (try self.callValue(handle, node)) |value| return value;
            },
            else => {},
        }
        return self.analyser.resolveTypeOfNode(.of(node, handle));
    }

    fn evalPreservingPointerIdentity(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
    ) Error!?Type {
        const value = try self.eval(handle, node) orelse return null;
        if (Value.hasPointerIdentity(value, 0) or value.pointerSize(self.analyser) == null) return value;
        const unwrapped = unwrapGroupedSource(&handle.tree, node);
        if (handle.tree.nodeTag(unwrapped) != .identifier) return value;
        return try self.staticCaptureValue(handle, unwrapped) orelse value;
    }

    fn evalAtomicPointer(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
    ) Error!?Type {
        const unwrapped = unwrapGroupedSource(&handle.tree, node);
        if (handle.tree.nodeTag(unwrapped) != .address_of)
            return self.evalPreservingPointerIdentity(handle, node);
        const operand_node = handle.tree.nodeData(unwrapped).node;
        const operand = try self.captureOperand(handle, operand_node, 0) orelse return null;
        const target = self.captureTargetOrTemporary(handle, operand_node, operand) orelse return null;
        return self.captureTargetPointer(target, operand.value, null);
    }

    fn evalTypedSource(self: *Interpreter, handle: *Handle, node: Ast.Node.Index, destination: Type) Error!?EvaluatedSource {
        return self.evalSourceWithType(handle, node, destination);
    }

    /// Evaluate a plain number literal directly in the destination integer or
    /// float type. Returns null for other expressions so callers keep the
    /// general result-location path.
    inline fn literalValueWithType(self: *Interpreter, handle: *Handle, node: Ast.Node.Index, destination: Type) Error!?Type {
        // Wide bodies repeat the same literal in a row; answer the common case
        // here so the resolver call stays on the cold path.
        const tree = &handle.tree;
        if (tree.nodeTag(node) == .number_literal) {
            const destination_index = switch (destination.data) {
                .ip_index => |payload| payload.index,
                else => null,
            };
            if (destination_index) |index| {
                const text = offsets.tokenToSlice(tree, tree.nodeMainToken(node));
                if (self.analyser.last_literal_type) |last| {
                    if (last.destination == index and std.mem.eql(u8, last.text, text)) return last.result;
                }
            }
        }
        return self.analyser.resolveLiteralWithType(handle, node, destination);
    }

    fn floatUnaryKind(name: []const u8) ?Analyser.ComptimeFloatUnaryKind {
        if (std.mem.eql(u8, name, "@sin")) return .sin;
        if (std.mem.eql(u8, name, "@cos")) return .cos;
        if (std.mem.eql(u8, name, "@tan")) return .tan;
        if (std.mem.eql(u8, name, "@exp")) return .exp;
        if (std.mem.eql(u8, name, "@exp2")) return .exp2;
        if (std.mem.eql(u8, name, "@log")) return .log;
        if (std.mem.eql(u8, name, "@log2")) return .log2;
        if (std.mem.eql(u8, name, "@log10")) return .log10;
        if (std.mem.eql(u8, name, "@sqrt")) return .sqrt;
        if (std.mem.eql(u8, name, "@floor")) return .floor;
        if (std.mem.eql(u8, name, "@ceil")) return .ceil;
        if (std.mem.eql(u8, name, "@trunc")) return .trunc;
        if (std.mem.eql(u8, name, "@round")) return .round;
        return null;
    }

    fn pointerCastValue(
        self: *Interpreter,
        destination: Type,
        operand: Type,
        qualifier_cast: ?Type.PointerQualifierCast,
    ) Error!?Type {
        if (operand.data == .type_info_value and operand.data.type_info_value.reflected_pointer != null) {
            const pointer = try self.analyser.materializeReflectedPointer(operand) orelse return null;
            return self.pointerCastValue(destination, pointer, qualifier_cast);
        }
        const source_type = try operand.typeOf(self.analyser);
        const preserves_identity = if (qualifier_cast) |kind|
            destination.preservesIdentityThroughQualifierCast(self.analyser, source_type, kind)
        else
            destination.preservesIdentityThroughPtrCast(self.analyser, source_type);
        if (!preserves_identity) return null;
        const destination_payload = self.optionalPayloadType(destination);
        const source_payload = self.optionalPayloadType(source_type);
        if (destination_payload) |payload_type| {
            if (source_payload == null) {
                const casted = try self.pointerCastValue(payload_type, operand, qualifier_cast) orelse return null;
                return @as(?Type, try Value.create(self.analyser, destination, .{ .optional = casted }));
            }
            if (operand.ipIndex()) |index| {
                if (self.analyser.ip.isNull(index))
                    return @as(?Type, try Value.create(self.analyser, destination, .{ .optional = null }));
                if (self.analyser.ip.isUndefined(index) or self.analyser.ip.isUnknown(index)) return null;
            }
            if (operand.data != .comptime_value or operand.data.comptime_value.data != .optional) return null;
            const payload = operand.data.comptime_value.data.optional orelse
                return @as(?Type, try Value.create(self.analyser, destination, .{ .optional = null }));
            const casted = try self.pointerCastValue(payload_type, payload, qualifier_cast) orelse return null;
            return @as(?Type, try Value.create(self.analyser, destination, .{ .optional = casted }));
        }
        if (source_payload != null) {
            if (operand.ipIndex()) |index| {
                if (self.analyser.ip.isNull(index) or self.analyser.ip.isUndefined(index) or
                    self.analyser.ip.isUnknown(index)) return null;
            }
            if (operand.data != .comptime_value or operand.data.comptime_value.data != .optional) return null;
            const payload = operand.data.comptime_value.data.optional orelse return null;
            return self.pointerCastValue(destination, payload, qualifier_cast);
        }
        if (destination.isManyPointerType(self.analyser)) {
            if (Value.sequence(operand)) |sequence| {
                const casted = try self.pointerCastSequenceValue(
                    destination,
                    source_type,
                    sequence,
                    qualifier_cast == null,
                );
                return @as(?Type, try Value.create(self.analyser, destination, .{ .sequence = casted }));
            }
            if (!destination.hasSamePointerElementType(self.analyser, source_type) and
                operand.data == .comptime_value and
                (operand.data.comptime_value.data == .reference or
                    operand.data.comptime_value.data == .pointee)) return null;
        }
        return switch (operand.data) {
            .comptime_value => |comptime_value| switch (comptime_value.data) {
                .reference => |reference| @as(?Type, try Value.create(self.analyser, destination, .{ .reference = reference })),
                .pointee => |pointee| @as(?Type, try Value.create(self.analyser, destination, .{ .pointee = pointee })),
                .numeric_pointer => |numeric_address| @as(?Type, try Value.create(self.analyser, destination, .{ .numeric_pointer = numeric_address })),
                .sequence => |sequence| blk: {
                    const casted = try self.pointerCastSequenceValue(
                        destination,
                        source_type,
                        sequence,
                        qualifier_cast == null,
                    );
                    break :blk @as(?Type, try Value.create(self.analyser, destination, .{ .sequence = casted }));
                },
                else => null,
            },
            else => null,
        };
    }

    fn evalPointerCastOperand(self: *Interpreter, handle: *Handle, node: Ast.Node.Index, destination: Type) Error!?Type {
        const tree = &handle.tree;
        const unwrapped = unwrapGroupedSource(tree, node);
        if (!ast.isBuiltinCall(tree, unwrapped) or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(unwrapped)), "@alignCast")) {
            return self.eval(handle, node);
        }
        var buffer: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, unwrapped).?;
        if (params.len != 1 or !self.tick()) return null;
        const operand = try self.eval(handle, params[0]) orelse return null;
        const source_type = try operand.typeOf(self.analyser);
        const aligned_type = try source_type.withAlignmentForPtrCast(self.analyser, destination) orelse return null;
        return self.pointerCastValue(aligned_type, operand, .increase_alignment);
    }

    fn pointerCastSequenceValue(
        self: *Interpreter,
        destination: Type,
        source: Type,
        sequence: Value.Sequence,
        allow_reinterpretation: bool,
    ) Error!Value.Sequence {
        var casted = sequence;
        if (!casted.elements_valid) return casted;
        const destination_element = destination.sequencePointerElementType(self.analyser) orelse {
            casted.elements_valid = false;
            return casted;
        };
        const source_element = source.sequencePointerElementType(self.analyser) orelse {
            casted.elements_valid = false;
            return casted;
        };
        if (destination_element.eql(source_element)) return casted;
        if (!allow_reinterpretation or !destination.isConstNonVolatilePointerType(self.analyser)) {
            casted.elements_valid = false;
            return casted;
        }

        const items = try self.analyser.arena.alloc(Type, casted.backing.len);
        for (casted.backing, items) |item, *result| {
            if (!(try item.typeOf(self.analyser)).eql(source_element)) {
                casted.elements_valid = false;
                return casted;
            }
            result.* = try self.analyser.resolveComptimeCastValue(
                destination_element,
                item,
                .bit_cast,
            ) orelse {
                casted.elements_valid = false;
                return casted;
            };
        }
        casted.backing = items;
        return casted;
    }

    fn pointerFromIntValue(self: *Interpreter, destination: Type, operand: Type) Error!?Type {
        const info = try destination.numericPointerInfo(self.analyser) orelse return null;
        const usize_type = Type.fromIP(self.analyser, .type_type, .usize_type);
        const address_value = try self.coerce(usize_type, operand) orelse return null;
        const numeric_address = self.analyser.ip.toInt(address_value.ipIndex() orelse return null, u64) orelse return null;
        if (numeric_address == 0 and !info.allows_zero) return null;
        if (numeric_address != 0 and info.alignment > 1 and numeric_address % info.alignment != 0) return null;
        if (!info.is_optional) {
            return @as(?Type, try Value.create(self.analyser, destination, .{ .numeric_pointer = numeric_address }));
        }
        if (numeric_address == 0) {
            return @as(?Type, try Value.create(self.analyser, destination, .{ .optional = null }));
        }
        const payload = try Value.create(self.analyser, info.payload_type, .{ .numeric_pointer = numeric_address });
        return @as(?Type, try Value.create(self.analyser, destination, .{ .optional = payload }));
    }

    fn fieldParentPointerValue(
        self: *Interpreter,
        destination: Type,
        field_name: []const u8,
        field_pointer: Type,
    ) Error!?Type {
        const optional_payload = self.optionalPayloadType(destination);
        const parent_pointer_type = optional_payload orelse destination;
        const pointer_instance = try parent_pointer_type.instanceTypeVal(self.analyser) orelse return null;
        if (pointer_instance.pointerSize(self.analyser) != .one) return null;
        const expected_parent = try self.analyser.resolveDerefType(pointer_instance) orelse return null;
        const expected_parent_type = try expected_parent.typeOf(self.analyser);
        if (field_pointer.data != .comptime_value) return null;

        const parent_pointer: Type = switch (field_pointer.data.comptime_value.data) {
            .reference => |reference| blk: {
                if (!parentFieldPathMatches(reference.path, field_name)) return null;
                const parent_path = reference.path[0 .. reference.path.len - 1];
                const parent = try self.readValuePath(reference.storage.value, parent_path) orelse return null;
                if (!(try parent.typeOf(self.analyser)).eql(expected_parent_type)) return null;
                const result = try self.analyser.arena.create(Value.Reference);
                result.* = .{ .storage = reference.storage, .path = parent_path };
                break :blk try Value.create(self.analyser, parent_pointer_type, .{ .reference = result });
            },
            .pointee => |pointee| blk: {
                if (!parentFieldPathMatches(pointee.path, field_name)) return null;
                const parent_path = pointee.path[0 .. pointee.path.len - 1];
                const root_value = pointee.root_value orelse pointee.temporary_value orelse
                    try self.staticPointeeRootValue(pointee) orelse return null;
                const parent = try self.readValuePath(root_value, parent_path) orelse return null;
                if (!(try parent.typeOf(self.analyser)).eql(expected_parent_type)) return null;
                var result = pointee;
                result.value = parent;
                result.path = parent_path;
                break :blk try Value.create(self.analyser, parent_pointer_type, .{ .pointee = result });
            },
            else => return null,
        };
        return if (optional_payload != null)
            @as(?Type, try Value.create(self.analyser, destination, .{ .optional = parent_pointer }))
        else
            parent_pointer;
    }

    fn parentFieldPathMatches(path: []const Value.Reference.Access, field_name: []const u8) bool {
        if (path.len == 0) return false;
        return switch (path[path.len - 1]) {
            .field => |name| std.mem.eql(u8, name, field_name),
            .tuple_index => |index| index == (std.fmt.parseUnsigned(usize, field_name, 10) catch return false),
            else => false,
        };
    }

    fn staticPointeeRootValue(self: *Interpreter, pointee: Value.Pointee) Error!?Type {
        if (!pointee.is_static) return null;
        const declaration: Analyser.DeclWithHandle = .{
            .decl = .{ .ast_node = pointee.source.node },
            .handle = pointee.source.handle,
            .container_type = pointee.container_type,
        };
        const declaration_node = switch (declaration.decl) {
            .ast_node => |node| node,
            else => return null,
        };
        const variable = declaration.handle.tree.fullVarDecl(declaration_node) orelse return null;
        const initializer = variable.ast.init_node.unwrap() orelse return null;
        const declaration_value = try declaration.resolveType(self.analyser) orelse return null;
        return self.evaluateTypedWithContainer(
            declaration.handle,
            initializer,
            try declaration_value.typeOf(self.analyser),
            declaration.container_type,
        );
    }

    fn evalSource(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?EvaluatedSource {
        return self.evalSourceWithType(handle, node, null);
    }

    fn aggregateResultReference(self: *Interpreter, handle: *Handle, result: ResultReference) Error!?ResultReference {
        var reference = result;
        while (true) {
            const current = try self.readReference(reference.target) orelse return null;
            const access: Value.Reference.Access, const payload_type: Type, const payload: Type = if (self.optionalPayloadType(reference.ty)) |ty| payload: {
                const value = try self.analyser.resolveOptionalUnwrap(current) orelse
                    try ty.instanceTypeVal(self.analyser) orelse return null;
                break :payload .{ .optional_payload, ty, value };
            } else if (self.errorUnionTypes(reference.ty)) |types| payload: {
                const value = if (try self.errorUnionValue(current)) |value| switch (value) {
                    .payload => |value_payload| value_payload,
                    .failure => try types.payload.instanceTypeVal(self.analyser) orelse return null,
                } else try types.payload.instanceTypeVal(self.analyser) orelse return null;
                break :payload .{ .error_union_payload, types.payload, value };
            } else return reference;
            const value = try Value.create(self.analyser, reference.ty, switch (access) {
                .optional_payload => .{ .optional = payload },
                .error_union_payload => .{ .error_union = .{ .payload = payload } },
                else => unreachable,
            });
            if (!try self.writeReference(handle, reference.target, value, null)) return null;
            reference = .{ .target = try self.extendReference(reference.target, access), .ty = payload_type };
        }
    }

    fn materializeAggregateReference(self: *Interpreter, handle: *Handle, reference: ResultReference) Error!bool {
        const analyser = self.analyser;
        const current = try self.readReference(reference.target) orelse return false;
        const value = if (self.assignmentAggregateLength(reference.ty)) |len| array: {
            if (Value.elements(current) != null) return true;
            if (len > self.budget.steps) return false;
            const items = try analyser.arena.alloc(Type, len);
            for (items, 0..) |*item, index| {
                item.* = try analyser.resolveBracketAccessType(current, .{ .single = index }) orelse unknown: {
                    const ty = try self.assignmentChildType(reference.ty, .{ .index = index }) orelse return false;
                    break :unknown try ty.instanceUnchecked(analyser);
                };
            }
            break :array try Value.create(analyser, reference.ty, .{ .array = items });
        } else fields: {
            if (Value.fieldEntries(current) != null) return true;
            const names = try analyser.metaFieldNames(reference.ty) orelse return false;
            if (names.len > self.budget.steps) return false;
            const fields = try analyser.arena.alloc(Value.Field, names.len);
            for (names, fields) |name, *field| {
                const ty = try self.assignmentChildType(reference.ty, .{ .field = name }) orelse return false;
                field.* = .{
                    .name = name,
                    .value = try analyser.resolveFieldAccess(current, name) orelse try ty.instanceUnchecked(analyser),
                };
            }
            break :fields try Value.create(analyser, reference.ty, .{ .fields = fields });
        };
        return self.writeReference(handle, reference.target, value, null);
    }

    fn aggregateInitResult(self: *Interpreter, handle: *Handle, value: Type, reference: ?ResultReference, source_node: ?Ast.Node.Index) Error!?EvaluatedSource {
        if (self.pending_flow != null) return null;
        if (reference) |target| {
            if (!try self.writeReference(handle, target.target, value, source_node)) return null;
            return self.storedResult();
        }
        return .{ .value = value, .source_node = source_node };
    }

    fn evalSourceWithType(self: *Interpreter, handle: *Handle, node: Ast.Node.Index, destination: ?Type) Error!?EvaluatedSource {
        return self.evalSourceWithResultLocation(handle, node, if (destination) |ty| .{ .ty = ty } else .none);
    }

    fn evalSourceWithResultLocation(self: *Interpreter, handle: *Handle, node: Ast.Node.Index, location: ResultLocation) Error!?EvaluatedSource {
        const inner_location = if (location == .reference) switch (handle.tree.nodeTag(node)) {
            .block,
            .block_semicolon,
            .block_two,
            .block_two_semicolon,
            .if_simple,
            .@"if",
            .for_simple,
            .@"for",
            .while_simple,
            .while_cont,
            .@"while",
            .@"switch",
            .switch_comma,
            .@"orelse",
            .@"catch",
            => blk: {
                const cached = try self.budget.result_pointer_needed.getOrPut(self.analyser.arena, .of(node, handle));
                if (!cached.found_existing) cached.value_ptr.* = @import("result_location.zig").needsPointer(&handle.tree, node);
                const requires_pointer = cached.value_ptr.* orelse return null;
                break :blk if (requires_pointer) location else ResultLocation{ .ty = location.reference.ty };
            },
            else => location,
        } else location;
        const result = try self.evalSourceWithResultLocationInner(handle, node, inner_location) orelse return null;
        if (self.pending_flow != null) return null;
        if (result.result_stored) return result;
        if (location == .reference) {
            if (!try self.writeReference(handle, location.reference.target, result.value, result.source_node)) return null;
            return self.storedResult();
        }
        if (location != .destructure) return result;
        const items = try self.mutableElements(result.value) orelse return null;
        if (items.len != location.destructure.len) return null;
        for (location.destructure, items) |*component, item| {
            if (!try self.storeDestructureComponent(handle, component, .{ .value = item, .source_node = null })) return null;
        }
        return self.storedResult();
    }

    fn evalSourceWithResultLocationInner(self: *Interpreter, handle: *Handle, node: Ast.Node.Index, location: ResultLocation) Error!?EvaluatedSource {
        if (self.analyser.typeof_comptime_values) |values| {
            if (values.get(.of(node, handle))) |cached| {
                return .{ .value = cached orelse return null, .source_node = null };
            }
        }
        const destination = location.resultType();
        if (self.pending_flow != null) return null;
        const tree = &handle.tree;
        if (destination) |ty| {
            if (tree.nodeTag(node) == .address_of) {
                if (ty.constMaterializedPointerChild(self.analyser)) |pointee_type| {
                    const operand = unwrapGroupedSource(tree, tree.nodeData(node).node);
                    var buffer: [2]Ast.Node.Index = undefined;
                    const is_anonymous = if (tree.fullArrayInit(&buffer, operand)) |literal|
                        literal.ast.type_expr == .none
                    else if (tree.fullStructInit(&buffer, operand)) |literal|
                        literal.ast.type_expr == .none
                    else
                        false;
                    if (is_anonymous) {
                        if (!self.tick()) return null;
                        // The pointer supplies the literal's result type.
                        // Evaluate its pointee once before materializing the
                        // temporary, so coercion does not repeat its effects.
                        const pointee = try self.evaluateTypedExpression(handle, operand, pointee_type) orelse return null;
                        const target = self.temporaryCaptureTarget(handle, operand, pointee);
                        return .{
                            .value = try Value.create(self.analyser, ty, .{ .pointee = target.pointee }),
                            .source_node = null,
                        };
                    }
                }
            }
        }
        if (location == .destructure) {
            var buffer: [2]Ast.Node.Index = undefined;
            if (tree.fullArrayInit(&buffer, node)) |literal| {
                if (literal.ast.type_expr == .none) {
                    if (!self.tick() or literal.ast.elements.len != location.destructure.len) return null;
                    // Anonymous tuple initializers write each element directly to its
                    // result location. Later elements observe earlier stores.
                    for (literal.ast.elements, location.destructure) |element, *component| {
                        if (component.* == .reference) {
                            _ = try self.evalSourceWithResultLocation(handle, element, .{ .reference = component.reference }) orelse return null;
                        } else {
                            const result = try self.evalSourceWithType(handle, element, component.resultType()) orelse return null;
                            if (!try self.storeDestructureComponent(handle, component, result)) return null;
                        }
                    }
                    return self.storedResult();
                }
            }
        }
        if (destination) |ty| if (ast.isBuiltinCall(tree, node)) {
            const name = tree.tokenSlice(tree.nodeMainToken(node));
            if (floatUnaryKind(name)) |float_kind| {
                if (!self.tick()) return null;
                var buffer: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, node).?;
                if (params.len != 1) return null;
                const result_type = self.payloadResultLocationType(ty);
                const operand = try self.evalSourceWithType(handle, params[0], result_type) orelse return null;
                return .{
                    .value = try self.analyser.resolveComptimeFloatUnaryValue(operand.value, float_kind) orelse return null,
                    .source_node = null,
                };
            }
            const kind: ?Analyser.ComptimeCastKind = if (std.mem.eql(u8, name, "@intCast"))
                .int_cast
            else if (std.mem.eql(u8, name, "@truncate"))
                .truncate
            else if (std.mem.eql(u8, name, "@bitCast"))
                .bit_cast
            else if (std.mem.eql(u8, name, "@intFromFloat"))
                .int_from_float
            else if (std.mem.eql(u8, name, "@floatFromInt"))
                .float_from_int
            else if (std.mem.eql(u8, name, "@floatCast"))
                .float_cast
            else
                null;
            const is_splat = std.mem.eql(u8, name, "@splat");
            const is_enum = std.mem.eql(u8, name, "@enumFromInt");
            const is_error = std.mem.eql(u8, name, "@errorCast");
            const is_pointer = std.mem.eql(u8, name, "@ptrCast");
            const is_pointer_from_int = std.mem.eql(u8, name, "@ptrFromInt");
            const is_field_parent = std.mem.eql(u8, name, "@fieldParentPtr");
            const qualifier_cast: ?Type.PointerQualifierCast = if (std.mem.eql(u8, name, "@constCast"))
                .discard_const
            else if (std.mem.eql(u8, name, "@volatileCast"))
                .discard_volatile
            else if (std.mem.eql(u8, name, "@alignCast"))
                .increase_alignment
            else
                null;
            const is_addr_space_cast = name.len == "@addrSpaceCast".len and std.mem.eql(u8, name, "@addrSpaceCast");
            if (is_field_parent) {
                if (!self.tick()) return null;
                var buffer: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, node).?;
                if (params.len != 2) return null;
                const name_value = try self.eval(handle, params[0]) orelse return null;
                if (name_value.data != .string_value) return null;
                const field_pointer = try self.evalPreservingPointerIdentity(handle, params[1]) orelse return null;
                const result_type = if (self.errorUnionTypes(ty)) |types| types.payload else ty;
                return .{
                    .value = try self.fieldParentPointerValue(
                        result_type,
                        name_value.data.string_value.bytes,
                        field_pointer,
                    ) orelse return null,
                    .source_node = null,
                };
            }
            if (kind != null or is_splat or is_enum or is_error or is_pointer or is_pointer_from_int or
                qualifier_cast != null or is_addr_space_cast)
            {
                if (!self.tick()) return null;
                var buffer: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, node).?;
                if (params.len != 1) return null;
                const operand = if (is_pointer)
                    try self.evalPointerCastOperand(handle, params[0], ty) orelse return null
                else
                    try self.eval(handle, params[0]) orelse return null;
                const result_type = if (kind != null or is_splat or is_enum)
                    self.payloadResultLocationType(ty)
                else if (is_error)
                    self.optionalPayloadType(ty) orelse ty
                else
                    ty;
                const value: ?Type = if (kind) |cast_kind|
                    try self.analyser.resolveComptimeCastValue(result_type, operand, cast_kind)
                else if (is_splat)
                    try self.analyser.resolveComptimeSplatValue(result_type, operand)
                else if (is_enum)
                    try self.analyser.resolveComptimeEnumFromIntValue(result_type, operand)
                else if (is_error)
                    try self.errorCastValue(result_type, operand)
                else if (is_pointer_from_int)
                    try self.pointerFromIntValue(ty, operand)
                else if (is_addr_space_cast)
                    try self.pointerCastValue(ty, operand, .change_address_space)
                else
                    try self.pointerCastValue(ty, operand, qualifier_cast);
                return .{ .value = value orelse return null, .source_node = null };
            }
        };
        if (destination) |ty| {
            const aggregate_type = self.payloadResultLocationType(ty);
            var struct_buffer: [2]Ast.Node.Index = undefined;
            if (tree.fullArrayInit(&struct_buffer, node)) |literal| {
                if (literal.ast.type_expr == .none and self.assignmentAggregateLength(aggregate_type) != null) {
                    if (!self.tick()) return null;
                    const reference = if (location == .reference)
                        try self.aggregateResultReference(handle, location.reference) orelse return null
                    else
                        null;
                    const value = try self.evaluateArrayInitWithTarget(handle, aggregate_type, literal.ast.elements, if (reference) |ref| ref.target else null, false) orelse return null;
                    return self.aggregateInitResult(handle, value, reference, node);
                }
            }
            if (tree.fullStructInit(&struct_buffer, node)) |literal| {
                if (literal.ast.type_expr == .none and
                    ((aggregate_type.isStructType(self.analyser) and !aggregate_type.isTupleType(self.analyser)) or self.isUnionType(aggregate_type)))
                {
                    if (!self.tick()) return null;
                    const reference = if (location == .reference)
                        try self.aggregateResultReference(handle, location.reference) orelse return null
                    else
                        null;
                    const value = try self.evaluateStructInitWithTarget(handle, aggregate_type, literal.ast.fields, if (reference) |ref| ref.target else null, false) orelse return null;
                    return self.aggregateInitResult(handle, value, reference, if (self.isUnionType(aggregate_type)) node else null);
                }
            }
        }
        var block_buffer: [2]Ast.Node.Index = undefined;
        if (tree.blockStatements(&block_buffer, node) != null) {
            if (!self.tick()) return null;
            return self.expressionResult(try self.block(handle, node, location, false));
        }
        return switch (tree.nodeTag(node)) {
            .@"comptime", .@"nosuspend" => blk: {
                if (!self.tick()) return null;
                break :blk self.evalSourceWithResultLocation(handle, tree.nodeData(node).node, location);
            },
            .grouped_expression => blk: {
                if (!self.tick()) return null;
                break :blk self.evalSourceWithResultLocation(handle, tree.nodeData(node).node_and_token[0], location);
            },
            .if_simple, .@"if" => blk: {
                if (!self.tick()) return null;
                const target = try self.ifTarget(handle, node) orelse break :blk .{
                    .value = try self.analyser.resolveTypeOfNode(.of(node, handle)) orelse return null,
                    .source_node = null,
                };
                break :blk switch (target) {
                    .none => .{
                        .value = Type.fromIP(self.analyser, .void_type, .void_value),
                        .source_node = null,
                    },
                    .node => |target_node| self.evalSourceWithResultLocation(handle, target_node, location),
                };
            },
            .for_simple, .@"for" => blk: {
                if (!self.tick()) return null;
                break :blk self.expressionResult(try self.forLoop(handle, tree.fullFor(node).?, true, location, false));
            },
            .while_simple, .while_cont, .@"while" => blk: {
                if (!self.tick()) return null;
                break :blk self.expressionResult(try self.whileLoop(handle, ast.fullWhile(tree, node).?, true, location, false));
            },
            .@"switch", .switch_comma => blk: {
                if (!self.tick()) return null;
                if (tree.switchFull(node).label_token != null)
                    break :blk self.expressionResult(try self.switchLoop(handle, node, true, location, false));
                const target = try self.switchTarget(handle, node) orelse {
                    if (self.pending_flow) |pending| {
                        self.pending_flow = null;
                        break :blk self.expressionResult(pending);
                    }
                    break :blk .{
                        .value = try self.analyser.resolveTypeOfNode(.of(node, handle)) orelse return null,
                        .source_node = null,
                    };
                };
                break :blk self.evalSourceWithResultLocation(handle, target, location);
            },
            .@"orelse" => blk: {
                if (!self.tick()) return null;
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                const optional = try self.eval(handle, lhs) orelse return null;
                break :blk switch (try self.optionalValue(optional) orelse break :blk .{
                    .value = try self.analyser.resolveTypeOfNode(.of(node, handle)) orelse return null,
                    .source_node = null,
                }) {
                    .absent => self.evalSourceWithResultLocation(handle, rhs, location),
                    .payload => |payload| .{ .value = payload, .source_node = null },
                };
            },
            .@"catch" => blk: {
                if (!self.tick()) return null;
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                const error_union = try self.eval(handle, lhs) orelse return null;
                break :blk switch (try self.errorUnionValue(error_union) orelse break :blk .{
                    .value = try self.analyser.resolveTypeOfNode(.of(node, handle)) orelse return null,
                    .source_node = null,
                }) {
                    .payload => |payload| .{ .value = payload, .source_node = null },
                    .failure => |failure| {
                        if (self.catchCaptureToken(handle, node)) |token| try self.bind(handle, token, failure);
                        break :blk self.evalSourceWithResultLocation(handle, rhs, location);
                    },
                };
            },
            else => .{
                .value = try self.eval(handle, node) orelse return null,
                .source_node = node,
            },
        };
    }

    fn integer(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?usize {
        return switch (try self.integerValue(handle, node) orelse return null) {
            .known => |value| std.math.cast(usize, value),
            .unknown => null,
        };
    }

    fn integerValue(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?IntegerValue {
        const value = try self.eval(handle, node) orelse return null;
        const payload = switch (value.data) {
            .ip_index => |payload| payload,
            else => return null,
        };
        switch (self.analyser.ip.zigTypeTag(payload.type) orelse return null) {
            .int, .comptime_int => {},
            else => return null,
        }
        const index = payload.index orelse return .unknown;
        if (self.analyser.ip.isUndefined(index)) return null;
        if (self.analyser.ip.isUnknown(index)) return .unknown;
        return .{ .known = self.analyser.ip.toInt(index, u64) orelse return null };
    }

    fn coerce(self: *Interpreter, destination: Type, value: Type) Error!?Type {
        if (!destination.is_type_val) return null;
        const destination_instance = try destination.instanceUnchecked(self.analyser);
        if (destination_instance.pointerSize(self.analyser) == .c) {
            const source_type = try value.typeOf(self.analyser);
            const source_index = source_type.ipIndex() orelse return null;
            const source_tag = self.analyser.ip.zigTypeTag(source_index) orelse return null;
            if (source_tag == .int or source_tag == .comptime_int)
                return self.pointerFromIntValue(destination, value);
        }
        const type_index = destination.ipIndex() orelse {
            if (value.ipIndex()) |index| {
                if (self.analyser.ip.isUndefined(index)) return try destination.instanceUnchecked(self.analyser);
                if (destination.data == .optional and self.analyser.ip.isNull(index))
                    return @as(?Type, try Value.create(self.analyser, destination, .{ .optional = null }));
            }
            if (self.hasConflictingNamedType(destination, try value.typeOf(self.analyser), 0)) return null;
            return value;
        };
        if (type_index == .type_type) return if (value.is_type_val) value else null;
        if (self.hasConflictingNamedType(destination, try value.typeOf(self.analyser), 0)) return null;
        if (value.data == .ip_index) {
            const coerced = try self.analyser.coerceComptimeIPValue(type_index, value) orelse return null;
            return Type.fromIP(self.analyser, type_index, coerced);
        }
        const source_type = try value.typeOf(self.analyser);
        if (source_type.ipIndex()) |source_type_index| {
            const source_value = Type.fromIP(self.analyser, source_type_index, null);
            _ = try self.analyser.coerceComptimeIPValue(type_index, source_value) orelse return null;
        }
        return switch (value.data) {
            .string_value => |string| blk: {
                var coerced = try self.analyser.stringValueWithType(string.bytes, destination);
                coerced.data.string_value.source = string.source;
                break :blk coerced;
            },
            .comptime_value => |comptime_value| switch (comptime_value.data) {
                .reference => |reference| try Value.create(self.analyser, destination, .{ .reference = reference }),
                .pointee => |pointee| try Value.create(self.analyser, destination, .{ .pointee = pointee }),
                .sequence => |sequence| try Value.create(self.analyser, destination, .{ .sequence = sequence }),
                else => value,
            },
            else => value,
        };
    }

    fn hasConflictingNamedType(self: *Interpreter, destination: Type, source: Type, depth: u8) bool {
        if (depth == 64) return true;
        if (destination.eql(source)) return false;
        return switch (destination.data) {
            .container => switch (source.data) {
                // Interpreted values can carry extra captured local bindings
                // that do not affect the container's identity. Require the
                // destination's parameters to match and ignore extras.
                .container => conflict: {
                    const destination_info = destination.data.container;
                    const source_info = source.data.container;
                    if (!destination_info.scope_handle.eql(source_info.scope_handle)) break :conflict true;
                    if (source_info.bound_params.count() < destination_info.bound_params.count()) break :conflict true;
                    for (destination_info.bound_params.keys(), destination_info.bound_params.values()) |key, value| {
                        const source_value = source_info.bound_params.get(key) orelse break :conflict true;
                        if (!value.eql(source_value)) break :conflict true;
                    }
                    break :conflict false;
                },
                // Literal syntax acquires its result type before this path.
                // A stored anonymous value has its own type, as named values do.
                .ip_index => |payload| switch (self.analyser.ip.zigTypeTag(payload.index orelse return false) orelse return false) {
                    .undefined => false,
                    else => true,
                },
                else => false,
            },
            .union_tag => source.data == .union_tag or source.data == .container,
            .optional => |child| optional: {
                if (source.ipIndex()) |index| if (self.analyser.ip.zigTypeTag(index) == .null) break :optional false;
                break :optional if (self.optionalPayloadType(source)) |source_child|
                    self.hasConflictingNamedType(child.*, source_child, depth + 1)
                else
                    self.hasConflictingNamedType(child.*, source, depth + 1);
            },
            .error_union => |info| if (self.errorUnionTypes(source)) |source_info|
                self.hasConflictingNamedType(info.payload.*, source_info.payload, depth + 1)
            else
                false,
            .array => |info| switch (source.data) {
                .array => |source_info| self.hasConflictingNamedType(info.elem_ty.*, source_info.elem_ty.*, depth + 1),
                else => false,
            },
            .tuple => |fields| tuple: {
                if (source.data != .tuple or fields.types.len != source.data.tuple.types.len) break :tuple false;
                for (fields.types, source.data.tuple.types) |field, source_field| {
                    if (self.hasConflictingNamedType(field, source_field, depth + 1)) break :tuple true;
                }
                break :tuple false;
            },
            .pointer => |info| switch (source.data) {
                .pointer => |source_info| self.hasConflictingNamedType(info.elem_ty.*, source_info.elem_ty.*, depth + 1),
                else => false,
            },
            .ip_index => |payload| switch (self.analyser.ip.indexToKey(payload.index orelse return false)) {
                .enum_type => source.isEnumType(self.analyser),
                .struct_type, .union_type => switch (source.data) {
                    .container => true,
                    .ip_index => |source_payload| switch (self.analyser.ip.zigTypeTag(source_payload.index orelse return false) orelse return false) {
                        .@"struct", .@"union" => true,
                        else => false,
                    },
                    else => false,
                },
                .optional_type => |info| optional: {
                    const child = Type.fromIP(self.analyser, .type_type, info.payload_type);
                    if (source.ipIndex()) |index| if (self.analyser.ip.zigTypeTag(index) == .null) break :optional false;
                    break :optional if (self.optionalPayloadType(source)) |source_child|
                        self.hasConflictingNamedType(child, source_child, depth + 1)
                    else
                        self.hasConflictingNamedType(child, source, depth + 1);
                },
                .error_union_type => |info| if (self.errorUnionTypes(source)) |source_info|
                    self.hasConflictingNamedType(Type.fromIP(self.analyser, .type_type, info.payload_type), source_info.payload, depth + 1)
                else
                    false,
                .array_type => |info| array: {
                    const child = Type.fromIP(self.analyser, .type_type, info.child);
                    break :array switch (source.data) {
                        .array => |source_info| self.hasConflictingNamedType(child, source_info.elem_ty.*, depth + 1),
                        .ip_index => |source_payload| switch (self.analyser.ip.indexToKey(source_payload.index orelse return false)) {
                            .array_type => |source_info| self.hasConflictingNamedType(child, Type.fromIP(self.analyser, .type_type, source_info.child), depth + 1),
                            else => false,
                        },
                        else => false,
                    };
                },
                .pointer_type => |info| pointer: {
                    const child = Type.fromIP(self.analyser, .type_type, info.elem_type);
                    break :pointer switch (source.data) {
                        .pointer => |source_info| self.hasConflictingNamedType(child, source_info.elem_ty.*, depth + 1),
                        .ip_index => |source_payload| switch (self.analyser.ip.indexToKey(source_payload.index orelse return false)) {
                            .pointer_type => |source_info| self.hasConflictingNamedType(child, Type.fromIP(self.analyser, .type_type, source_info.elem_type), depth + 1),
                            else => false,
                        },
                        else => false,
                    };
                },
                else => false,
            },
            else => false,
        };
    }

    fn bind(self: *Interpreter, handle: *Handle, token: Ast.TokenIndex, value: Type) Error!void {
        try self.bindings.put(self.analyser.arena, .{ .handle = handle, .token = token }, value);
    }

    /// The innermost scope and its document for a source index. The answer
    /// stays valid until the next child scope starts, so a loop body resolves
    /// it once instead of walking the scope tree for every statement.
    const ScopeAt = struct {
        handle: *Handle,
        document_scope: *const Analyser.DocumentScope,
        scope: Analyser.Scope.Index,
        start: usize,
        end: usize,
    };

    fn scopeAt(self: *Interpreter, handle: *Handle, source_index: usize) Error!struct {
        document_scope: *const Analyser.DocumentScope,
        scope: Analyser.Scope.Index,
    } {
        if (self.scope_at) |cached| {
            if (cached.handle == handle and
                source_index >= cached.start and source_index < cached.end)
                return .{ .document_scope = cached.document_scope, .scope = cached.scope };
        }
        const document_scope = try handle.getDocumentScope();
        const scope = Analyser.innermostScopeAtIndex(document_scope, source_index);
        const scope_loc = document_scope.getScopeLoc(scope);
        var end: usize = scope_loc.end;
        const children = document_scope.getScopeChildScopesConst(scope);
        const scope_locs = document_scope.scopes.items(.loc);
        // Children are sorted by start; the first one starting after this
        // index bounds the range where this answer remains innermost.
        var low: usize = 0;
        var high: usize = children.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (scope_locs[@intFromEnum(children[mid])].start <= source_index)
                low = mid + 1
            else
                high = mid;
        }
        if (low < children.len) end = @min(end, scope_locs[@intFromEnum(children[low])].start);
        self.scope_at = .{
            .handle = handle,
            .document_scope = document_scope,
            .scope = scope,
            .start = source_index,
            .end = end,
        };
        return .{ .document_scope = document_scope, .scope = scope };
    }

    pub fn cell(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?*Value.Cell {
        if (self.cells.count() == 0) return null;
        const tree = &handle.tree;
        if (tree.nodeTag(node) != .identifier) return null;
        const token = tree.nodeMainToken(node);
        var name: []const u8 = undefined;
        var name_cached = false;
        if (self.cell_name_cache) |cache| {
            const entry = &cache[self.cellNameCacheSlot(node)];
            if (entry.handle == handle and entry.node == @intFromEnum(node)) {
                name = entry.name;
                name_cached = true;
            }
        }
        if (!name_cached) {
            name = offsets.identifierTokenToNameSlice(tree, token);
            if (self.ensureCellNameCache()) |cache| {
                cache[self.cellNameCacheSlot(node)] = .{
                    .handle = handle,
                    .node = @intFromEnum(node),
                    .name = name,
                };
            }
        }
        const source_index = tree.tokenStart(token);
        const scope_info = try self.scopeAt(handle, source_index);
        // A loop body resolves the same variable through a different
        // identifier node on every iteration; the previous declaration and
        // its cell usually apply without hashing either key again.
        if (self.last_cell_decl) |last| {
            if (last.handle == handle and last.scope == scope_info.scope and
                std.mem.eql(u8, last.name, name))
                return last.cell;
        }
        const key: CellDeclarationKey = .{ .handle = handle, .scope = scope_info.scope, .name = name };
        const decl: ?CellDeclaration = (if (self.cell_declarations.get(key)) |cached| cached else cached: {
            const lookup = try self.analyser.lookupSymbolGlobalFromScope(
                handle,
                scope_info.document_scope,
                scope_info.scope,
                name,
                source_index,
            );
            const entry: ?CellDeclaration = if (lookup) |declaration|
                .{ .decl = declaration, .token = declaration.nameToken() }
            else
                null;
            try self.cell_declarations.put(self.analyser.arena, key, entry);
            break :cached entry;
        });
        const storage: ?*Value.Cell = if (decl) |declaration|
            self.cells.get(.{ .handle = declaration.decl.handle, .token = declaration.token })
        else
            null;
        self.last_cell_decl = .{
            .handle = handle,
            .scope = scope_info.scope,
            .name = name,
            .cell = storage,
        };
        return storage;
    }

    pub fn read(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?Type {
        const storage = try self.cell(handle, node) orelse return null;
        return storage.snapshot();
    }

    pub fn address(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?Type {
        const target = try self.referenceForNode(handle, node) orelse return null;
        return self.referenceValue(target);
    }

    fn referenceValue(self: *Interpreter, target: *Value.Reference) Error!?Type {
        const current = try self.borrowReference(target) orelse return null;
        const ty = try self.analyser.resolveAddressOf(false, current);
        return try Value.create(self.analyser, try ty.typeOf(self.analyser), .{ .reference = target });
    }

    /// Recognize paths whose base is already held by this interpreter. Do not
    /// speculatively evaluate calls: a failed lookup must not repeat effects.
    fn isLocalReferenceExpression(self: *Interpreter, handle: *Handle, node: Ast.Node.Index, depth: u8) Error!bool {
        if (depth == 128) return false;
        const tree = &handle.tree;
        const base = switch (tree.nodeTag(node)) {
            .identifier => {
                if (try self.cell(handle, node) != null) return true;
                const token = tree.nodeMainToken(node);
                const name = offsets.identifierTokenToNameSlice(tree, token);
                const decl = try self.analyser.lookupSymbolGlobal(handle, name, tree.tokenStart(token)) orelse return false;
                const value = self.bindings.get(.{ .handle = decl.handle, .token = decl.nameToken() }) orelse return false;
                return value.data == .comptime_value and value.data.comptime_value.data == .reference;
            },
            .array_access => tree.nodeData(node).node_and_node[0],
            .field_access, .unwrap_optional, .grouped_expression => tree.nodeData(node).node_and_token[0],
            .deref => tree.nodeData(node).node,
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => blk: {
                if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@field")) return false;
                var buffer: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, node).?;
                if (params.len != 2) return false;
                break :blk params[0];
            },
            else => return false,
        };
        return self.isLocalReferenceExpression(handle, base, depth + 1);
    }

    const FieldReference = struct {
        target: *Value.Reference,
        value: Type,
        name: []const u8,
        /// Field position in the materialized aggregate's field array. This
        /// order can differ from the generated container's declaration order.
        position: ?usize = null,
    };

    /// One allocation for a single-field reference and its path.
    const FieldReferenceBundle = struct {
        reference: Value.Reference,
        path: [1]Value.Reference.Access,
    };

    const FieldTokenCacheEntry = struct {
        tree: ?*const Ast = null,
        index: ?*const FieldIndex = null,
        token_plus_one: u32 = 0,
        name_end: u32 = 0,
        position_plus_one: u32 = 0,
    };
    const CellNameCacheEntry = struct {
        handle: ?*Handle = null,
        node: u32 = 0,
        name: []const u8 = &.{},
    };
    const field_token_cache_initial_size = 1024;
    const field_token_cache_max_size = 8192;

    fn cellNameCacheSlot(self: *const Interpreter, node: Ast.Node.Index) usize {
        return (@as(u32, @intFromEnum(node)) *% 2654435761) >> self.cell_name_cache_shift;
    }

    fn ensureCellNameCache(self: *Interpreter) ?[]CellNameCacheEntry {
        if (self.cell_name_cache) |cache| return cache;
        const cache = Analyser.allocUninitialized(CellNameCacheEntry, self.analyser.arena, field_token_cache_initial_size) catch return null;
        for (cache) |*entry| entry.* = .{};
        self.cell_name_cache = cache;
        self.cell_name_cache_shift = @intCast(32 - std.math.log2_int(usize, field_token_cache_initial_size));
        return cache;
    }

    fn fieldTokenCacheSlot(self: *const Interpreter, token: Ast.TokenIndex) usize {
        return (@as(u32, token) *% 2654435761) >> self.field_token_cache_shift;
    }

    /// Size the table from the aggregate width: a table smaller than the
    /// aggregate would evict entries before the next loop iteration. Field
    /// statements use several tokens each, so the table is scaled up to keep
    /// distinct tokens from colliding in one slot.
    fn ensureFieldTokenCache(self: *Interpreter, field_count: usize) Error![]FieldTokenCacheEntry {
        const rounded = std.math.ceilPowerOfTwo(usize, field_count * 8) catch field_token_cache_max_size;
        const size = @min(@max(field_token_cache_initial_size, rounded), field_token_cache_max_size);
        if (self.field_token_cache) |cache| {
            if (cache.len >= size) return cache;
        }
        const cache = try Analyser.allocUninitialized(FieldTokenCacheEntry, self.analyser.arena, size);
        for (cache) |*entry| entry.* = .{};
        self.field_token_cache = cache;
        self.field_token_cache_shift = @intCast(32 - std.math.log2_int(usize, size));
        return cache;
    }

    /// Look up a field token in the loop cache. Returns the cached name, and
    /// fills `position` and `value` when the cached position still applies.
    noinline fn cachedFieldToken(
        self: *Interpreter,
        tree: *const Ast,
        token: Ast.TokenIndex,
        aggregate: ?*const Value,
        position: *?usize,
        value: *?Type,
    ) ?[]const u8 {
        const stored_value = aggregate orelse return null;
        if (stored_value.data != .fields) return null;
        const index = stored_value.field_index orelse return null;
        const cache = self.field_token_cache orelse return null;
        const entry = &cache[self.fieldTokenCacheSlot(token)];
        if (entry.token_plus_one != token +% 1 or entry.tree != tree or entry.index != index) return null;
        if (entry.position_plus_one != 0 and entry.position_plus_one - 1 < stored_value.data.fields.len) {
            position.* = entry.position_plus_one - 1;
            value.* = stored_value.data.fields[position.*.?].value;
        }
        return tree.source[tree.tokenStart(token)..entry.name_end];
    }

    /// Store a loop-cache lookup result. Only plain source identifiers can be
    /// reconstructed from the token range; quoted names keep scanning.
    noinline fn storeFieldToken(
        self: *Interpreter,
        tree: *const Ast,
        token: Ast.TokenIndex,
        stored_value: *const Value,
        field_name: []const u8,
        position: ?usize,
    ) Error!void {
        const index = stored_value.field_index orelse return;
        const start = tree.tokenStart(token);
        if (tree.tokenTag(token) != .identifier or tree.source[start] == '@' or
            @intFromPtr(field_name.ptr) != @intFromPtr(tree.source.ptr) + start) return;
        const cache = try self.ensureFieldTokenCache(stored_value.data.fields.len);
        cache[self.fieldTokenCacheSlot(token)] = .{
            .tree = tree,
            .index = index,
            .token_plus_one = token +% 1,
            .name_end = @intCast(start + field_name.len),
            .position_plus_one = if (position) |p| @intCast(p + 1) else 0,
        };
    }

    /// Resolve a field access on a local variable cell. The value obtained
    /// while validating the field is returned so compound assignments do not
    /// resolve the same path twice.
    const FieldReferenceParts = struct {
        storage: *Value.Cell,
        value: Type,
        name: []const u8,
        position: ?usize,
    };

    /// Resolve a field access on a local variable cell without allocating a
    /// reference. Compound assignments write through the known position and
    /// only need the bundle for the rare name-based fallback.
    fn localFieldReferenceParts(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
    ) Error!?FieldReferenceParts {
        const tree = &handle.tree;
        if (tree.nodeTag(node) != .field_access) return null;
        const base, const field_token = tree.nodeData(node).node_and_token;
        if (tree.nodeTag(base) != .identifier) return null;
        const storage = try self.cell(handle, base) orelse return null;
        const stored = storage.value;
        const aggregate: ?*const Value = if (stored.data == .comptime_value) blk: {
            const stored_value = stored.data.comptime_value;
            if (stored_value.data == .reference) return null;
            // Avoid copying the aggregate type out of the value just to test
            // whether the access is a tuple field.
            if (stored_value.ty.isTupleType(self.analyser)) return null;
            break :blk stored_value;
        } else blk: {
            if ((try stored.typeOf(self.analyser)).isTupleType(self.analyser)) return null;
            break :blk null;
        };
        var position: ?usize = null;
        var value: ?Type = null;
        var cached_name: ?[]const u8 = null;
        // Only a loop body resolves the same field token more than once.
        const use_cache = self.loop_depth != 0;
        if (use_cache) {
            cached_name = self.cachedFieldToken(tree, field_token, aggregate, &position, &value);
        }
        const field_name = cached_name orelse try self.analyser.identifierTokenName(tree, field_token) orelse return null;
        if (cached_name == null) {
            if (aggregate) |stored_value| {
                if (stored_value.data == .fields) {
                    position = stored_value.fieldIndex(field_name);
                    if (position) |p| value = stored_value.data.fields[p].value;
                    if (use_cache) try self.storeFieldToken(tree, field_token, stored_value, field_name, position);
                }
            }
        }
        const field_value = value orelse try self.analyser.resolveFieldAccess(stored, field_name) orelse return null;
        return .{ .storage = storage, .value = field_value, .name = field_name, .position = position };
    }

    fn localFieldReference(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
    ) Error!?FieldReference {
        const parts = try self.localFieldReferenceParts(handle, node) orelse return null;
        const bundle = try self.analyser.arena.create(FieldReferenceBundle);
        bundle.path[0] = .{ .field = parts.name };
        bundle.reference = .{ .storage = parts.storage, .path = &bundle.path };
        return .{ .target = &bundle.reference, .value = parts.value, .name = parts.name, .position = parts.position };
    }

    fn referenceForNode(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?*Value.Reference {
        if (try self.cell(handle, node)) |storage| {
            const result = try self.analyser.arena.create(Value.Reference);
            result.* = .{ .storage = storage, .path = &.{} };
            return result;
        }
        const tree = &handle.tree;
        if (ast.isBuiltinCall(tree, node) and
            std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@field"))
        {
            var buffer: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&buffer, node).?;
            if (params.len != 2) return null;
            // Capture the base location before name side effects. Pointer
            // lvalues reload after the name; aggregate lvalues stay pinned.
            const base_reference = try self.referenceForNode(handle, params[0]);
            const base_value = if (base_reference == null) try self.eval(handle, params[0]) orelse return null else null;
            const name_value = try self.eval(handle, params[1]) orelse return null;
            if (name_value.data != .string_value) return null;
            const field_name = name_value.data.string_value.bytes;
            const loaded = if (base_reference) |reference|
                try self.borrowReference(reference) orelse return null
            else
                base_value.?;
            const parent = if (loaded.data == .comptime_value and loaded.data.comptime_value.data == .reference)
                loaded.data.comptime_value.data.reference
            else
                base_reference orelse return null;
            const current = try self.borrowReference(parent) orelse return null;
            // Declarations on type values are not aggregate field references.
            if (current.is_type_val) return null;
            if (try self.analyser.resolveComptimeFieldValue(current, field_name) == null) return null;
            return self.extendReference(
                parent,
                try self.aggregateFieldAccess(current, field_name),
            );
        }
        switch (tree.nodeTag(node)) {
            .array_access => {
                const base, const index_node = tree.nodeData(node).node_and_node;
                const parent = try self.aggregateReference(handle, base) orelse return null;
                const current = try self.borrowReference(parent) orelse return null;
                const len = if (try self.mutableElements(current)) |items| items.len else self.assignmentAggregateLength(try current.typeOf(self.analyser)) orelse return null;
                const index = try self.integer(handle, index_node) orelse return null;
                if (index > len or
                    (index == len and
                        try self.analyser.resolveBracketAccessType(current, .{ .single = index }) == null)) return null;
                return self.extendReference(parent, try self.aggregateIndexAccess(current, index));
            },
            .field_access => {
                const base, const field_token = tree.nodeData(node).node_and_token;
                const field_name = try self.analyser.identifierTokenName(tree, field_token) orelse return null;
                // A local variable base is already a stable cell. Build the
                // field reference directly instead of creating and borrowing
                // an intermediate root reference.
                if (try self.localFieldReference(handle, node)) |pair| return pair.target;
                const parent = try self.aggregateReference(handle, base) orelse return null;
                const current = try self.borrowReference(parent) orelse return null;
                const aggregate_type = try current.typeOf(self.analyser);
                if (aggregate_type.isTupleType(self.analyser)) {
                    const index = std.fmt.parseUnsigned(usize, field_name, 10) catch return null;
                    const items = try self.mutableElements(current) orelse return null;
                    if (index >= items.len) return null;
                    return self.extendReference(parent, .{ .tuple_index = index });
                }
                if (try self.analyser.resolveFieldAccess(current, field_name) == null) return null;
                return self.extendReference(parent, .{ .field = field_name });
            },
            .unwrap_optional => {
                const base = tree.nodeData(node).node_and_token[0];
                const parent = try self.aggregateReference(handle, base) orelse return null;
                const current = try self.borrowReference(parent) orelse return null;
                if (try self.analyser.resolveOptionalUnwrap(current) == null) return null;
                return self.extendReference(parent, .optional_payload);
            },
            .deref => {
                const pointer = try self.eval(handle, tree.nodeData(node).node) orelse return null;
                if (pointer.data != .comptime_value or pointer.data.comptime_value.data != .reference) return null;
                return pointer.data.comptime_value.data.reference;
            },
            .grouped_expression => return self.referenceForNode(handle, tree.nodeData(node).node_and_token[0]),
            else => return null,
        }
    }

    fn aggregateReference(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?*Value.Reference {
        const reference = try self.referenceForNode(handle, node);
        const value = if (reference) |target|
            try self.borrowReference(target) orelse return null
        else
            try self.eval(handle, node) orelse return null;
        if (value.data == .comptime_value and value.data.comptime_value.data == .reference)
            return value.data.comptime_value.data.reference;
        return reference;
    }

    fn extendReference(self: *Interpreter, reference_value: *Value.Reference, access: Value.Reference.Access) Error!*Value.Reference {
        const path = try self.analyser.arena.alloc(Value.Reference.Access, reference_value.path.len + 1);
        @memcpy(path[0..reference_value.path.len], reference_value.path);
        path[reference_value.path.len] = access;
        const result = try self.analyser.arena.create(Value.Reference);
        result.* = .{ .storage = reference_value.storage, .path = path };
        return result;
    }

    pub fn readReference(self: *Interpreter, target: *Value.Reference) Error!?Type {
        target.storage.freezePath(target.path);
        return self.borrowReference(target);
    }

    /// The returned value and its descendants must not escape without first
    /// freezing the corresponding ownership path in the cell.
    fn borrowReference(self: *Interpreter, target: *Value.Reference) Error!?Type {
        return self.readValuePath(target.storage.value, target.path);
    }

    fn coerceAssignmentTo(self: *Interpreter, destination: Type, value: Type) Error!?Type {
        return try self.coerce(destination, value) orelse
            try destination.instanceTypeVal(self.analyser);
    }

    pub fn assignmentChildType(
        self: *Interpreter,
        aggregate_type: Type,
        access: Value.Reference.Access,
    ) Error!?Type {
        const aggregate = try aggregate_type.instanceTypeVal(self.analyser) orelse return null;
        const child = switch (access) {
            .index, .tuple_index => |index| child: {
                if (aggregate_type.ipIndex()) |aggregate_index| {
                    switch (self.analyser.ip.indexToKey(aggregate_index)) {
                        .array_type => |array| if (index < array.len)
                            break :child Type.fromIP(self.analyser, .type_type, array.child),
                        else => {},
                    }
                }
                break :child try self.analyser.resolveBracketAccessType(aggregate, .{ .single = index }) orelse return null;
            },
            .field => |name| try self.analyser.resolveComptimeFieldTypeValue(aggregate_type, name) orelse return null,
            .optional_payload => try self.analyser.resolveOptionalUnwrap(aggregate) orelse return null,
            .error_union_payload => try self.analyser.resolveUnwrapErrorUnionType(aggregate, .payload) orelse return null,
        };
        return @as(?Type, if (child.is_type_val) child else try child.typeOf(self.analyser));
    }

    fn isOptionalOrNullValue(self: *Interpreter, value: Type) Error!bool {
        const source_type = try value.typeOf(self.analyser);
        return switch (source_type.data) {
            .optional => true,
            .ip_index => |payload| switch (self.analyser.ip.indexToKey(payload.index orelse return false)) {
                .optional_type => true,
                .simple_type => |simple| simple == .null_type,
                else => false,
            },
            else => false,
        };
    }

    fn optionalPayloadType(self: *Interpreter, destination: Type) ?Type {
        if (!destination.is_type_val) return null;
        return switch (destination.data) {
            .optional => |payload| payload.*,
            .ip_index => |payload| switch (self.analyser.ip.indexToKey(payload.index orelse return null)) {
                .optional_type => |optional| Type.fromIP(self.analyser, .type_type, optional.payload_type),
                else => null,
            },
            else => null,
        };
    }

    pub fn payloadResultLocationType(self: *Interpreter, destination: Type) Type {
        var result = destination;
        while (true) {
            if (self.optionalPayloadType(result)) |payload| {
                result = payload;
                continue;
            }
            if (self.errorUnionTypes(result)) |types| {
                result = types.payload;
                continue;
            }
            return result;
        }
    }

    const ErrorUnionTypes = struct {
        error_set: ?Type,
        payload: Type,
    };

    fn errorUnionTypes(self: *Interpreter, ty: Type) ?ErrorUnionTypes {
        if (!ty.is_type_val) return null;
        return switch (ty.data) {
            .error_union => |info| .{
                .error_set = if (info.error_set) |error_set| error_set.* else null,
                .payload = info.payload.*,
            },
            .ip_index => |value| switch (self.analyser.ip.indexToKey(value.index orelse return null)) {
                .error_union_type => |info| .{
                    .error_set = if (info.error_set_type != .none)
                        Type.fromIP(self.analyser, .type_type, info.error_set_type)
                    else
                        null,
                    .payload = Type.fromIP(self.analyser, .type_type, info.payload_type),
                },
                else => null,
            },
            else => null,
        };
    }

    fn isErrorValue(self: *Interpreter, value: Type) bool {
        const index = value.ipIndex() orelse return false;
        return self.analyser.ip.indexToKey(index) == .error_value;
    }

    fn isErrorUnionValue(self: *Interpreter, value: Type) Error!bool {
        if (value.data == .comptime_value and value.data.comptime_value.data == .error_union) return true;
        return self.errorUnionTypes(try value.typeOf(self.analyser)) != null;
    }

    fn errorUnionValue(self: *Interpreter, value: Type) Error!?Value.ErrorUnion {
        const resolved = try self.deref(value) orelse return null;
        if (resolved.data == .comptime_value and resolved.data.comptime_value.data == .error_union) {
            return resolved.data.comptime_value.data.error_union;
        }
        if (self.isErrorValue(resolved)) return .{ .failure = resolved };
        return null;
    }

    fn errorCastValue(self: *Interpreter, destination: Type, value: Type) Error!?Type {
        const source_type = try value.typeOf(self.analyser);
        const source_error_union = self.errorUnionTypes(source_type);
        if (self.errorUnionTypes(destination)) |destination_types| {
            if (source_error_union) |source_types| {
                if (!source_types.payload.eql(destination_types.payload)) return null;
            } else if (!source_type.isErrorSetType(self.analyser)) return null;

            const resolved = try self.errorUnionValue(value) orelse
                return destination.instanceTypeVal(self.analyser);
            const casted: Value.ErrorUnion = switch (resolved) {
                .payload => |payload| .{ .payload = payload },
                .failure => |failure| .{ .failure = if (destination_types.error_set) |error_set|
                    try errorSetCastValue(self.analyser, error_set, failure) orelse return null
                else
                    failure },
            };
            return @as(?Type, try Value.create(self.analyser, destination, .{ .error_union = casted }));
        }
        if (source_error_union != null) return null;
        return errorSetCastValue(self.analyser, destination, value);
    }

    fn catchCaptureToken(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) ?Ast.TokenIndex {
        _ = self;
        const token = handle.tree.nodeMainToken(node) + 2;
        if (token >= handle.tree.tokens.len or
            handle.tree.tokenTag(token - 1) != .pipe or
            handle.tree.tokenTag(token) != .identifier) return null;
        return token;
    }

    fn coerceArrayLiteral(
        self: *Interpreter,
        handle: *Handle,
        destination: Type,
        value: Type,
        item_nodes: []const Ast.Node.Index,
        allow_invalid: bool,
    ) Error!?Type {
        const coerced = try self.analyser.arena.alloc(Type, item_nodes.len);
        for (item_nodes, coerced, 0..) |item_node, *result, index| {
            const item = try self.analyser.resolveBracketAccessType(value, .{ .single = index }) orelse return null;
            const element_type = try self.assignmentChildType(destination, .{ .index = index }) orelse return null;
            result.* = try self.coerceFromSource(
                handle,
                element_type,
                item,
                item_node,
                null,
                allow_invalid,
            ) orelse return null;
        }
        return @as(?Type, try Value.create(self.analyser, destination, .{ .array = coerced }));
    }

    fn unknownArray(self: *Interpreter, destination: Type, len: usize) Error!?Type {
        const items = try self.analyser.arena.alloc(Type, len);
        for (items, 0..) |*item, index| {
            const element_type = try self.assignmentChildType(destination, .{ .index = index }) orelse return null;
            item.* = try element_type.instanceTypeVal(self.analyser) orelse return null;
        }
        return @as(?Type, try Value.create(self.analyser, destination, .{ .array = items }));
    }

    fn coerceFieldLiteral(
        self: *Interpreter,
        handle: *Handle,
        destination: Type,
        fields: []const Value.Field,
        field_nodes: []const Ast.Node.Index,
        allow_invalid: bool,
    ) Error!?Type {
        if (fields.len != field_nodes.len) return null;
        const tree = &handle.tree;
        const coerced = try self.analyser.arena.alloc(Value.Field, fields.len);
        var nodes_by_name: std.StringHashMapUnmanaged(Ast.Node.Index) = .empty;
        defer nodes_by_name.deinit(self.analyser.gpa);
        for (fields, coerced, 0..) |field, *result, position| {
            const field_type = try self.assignmentChildType(destination, .{ .field = field.name }) orelse return null;
            const field_node = source: {
                // Evaluation normally retains source order. Only construct a
                // secondary lookup when an aggregate was reordered.
                const direct = field_nodes[position];
                const name_token = tree.firstToken(direct) - 2;
                if (tree.tokenTag(name_token) != .identifier) return null;
                const name = try self.analyser.identifierTokenName(tree, name_token) orelse return null;
                if (std.mem.eql(u8, field.name, name)) break :source direct;
                if (fields.len >= FieldIndex.minimum_fields) {
                    if (nodes_by_name.count() == 0) {
                        try nodes_by_name.ensureTotalCapacity(self.analyser.gpa, @intCast(field_nodes.len));
                        for (field_nodes) |node| {
                            const token = tree.firstToken(node) - 2;
                            if (tree.tokenTag(token) != .identifier) return null;
                            const field_name = try self.analyser.identifierTokenName(tree, token) orelse return null;
                            const entry = nodes_by_name.getOrPutAssumeCapacity(field_name);
                            if (!entry.found_existing) entry.value_ptr.* = node;
                        }
                    }
                    break :source nodes_by_name.get(field.name) orelse return null;
                }
                for (field_nodes) |node| {
                    const token = tree.firstToken(node) - 2;
                    if (tree.tokenTag(token) != .identifier) return null;
                    const field_name = try self.analyser.identifierTokenName(tree, token) orelse return null;
                    if (std.mem.eql(u8, field.name, field_name)) break :source node;
                }
                return null;
            };
            result.* = .{
                .name = field.name,
                .value = try self.coerceFromSource(
                    handle,
                    field_type,
                    field.value,
                    field_node,
                    null,
                    allow_invalid,
                ) orelse return null,
            };
            if (try self.comptimeFieldDefault(destination, field.name)) |default| {
                if (!result.value.eql(default)) return null;
                result.value = default;
            }
        }
        return @as(?Type, try Value.create(self.analyser, destination, .{ .fields = coerced }));
    }

    fn assignmentAggregateLength(self: *Interpreter, destination: Type) ?usize {
        if (!destination.is_type_val) return null;
        const len: u64 = switch (destination.data) {
            .array => |array| array.elem_count orelse return null,
            .vector => |vector| vector.len,
            .tuple => |items| items.types.len,
            .ip_index => |payload| switch (self.analyser.ip.indexToKey(payload.index orelse return null)) {
                .array_type => |array| array.len,
                .vector_type => |vector| vector.len,
                .tuple_type => |tuple| tuple.types.len,
                else => return null,
            },
            else => return null,
        };
        return std.math.cast(usize, len);
    }

    fn unwrapGroupedSource(tree: *const Ast, node: Ast.Node.Index) Ast.Node.Index {
        var result = node;
        while (tree.nodeTag(result) == .grouped_expression) {
            result = tree.nodeData(result).node_and_token[0];
        }
        return result;
    }

    fn coerceAssignmentFromSource(
        self: *Interpreter,
        handle: *Handle,
        destination: Type,
        value: Type,
        source_node: ?Ast.Node.Index,
        declared_array_len: ?usize,
    ) Error!?Type {
        return self.coerceFromSource(handle, destination, value, source_node, declared_array_len, true);
    }

    fn coerceFromSource(
        self: *Interpreter,
        handle: *Handle,
        destination: Type,
        value: Type,
        source_node: ?Ast.Node.Index,
        declared_array_len: ?usize,
        allow_invalid: bool,
    ) Error!?Type {
        const analyser = self.analyser;
        const tree = &handle.tree;
        const source_is_unknown = if (value.ipIndex()) |index|
            analyser.ip.isUndefined(index) or analyser.ip.isUnknown(index)
        else
            false;
        // Result-location writes frequently assign a value that already has the
        // destination type. Skip the full coercion walk for known values.
        if (!source_is_unknown and value.ipIndex() != null and
            destination.eql(try value.typeOf(analyser)))
        {
            return value;
        }
        if (self.errorUnionTypes(destination)) |types| {
            if (source_is_unknown) return self.coerce(destination, value);
            if (try self.errorUnionValue(value)) |error_union| {
                const coerced = switch (error_union) {
                    .payload => |payload| Value.ErrorUnion{ .payload = try self.coerceFromSource(
                        handle,
                        types.payload,
                        payload,
                        source_node,
                        declared_array_len,
                        allow_invalid,
                    ) orelse return null },
                    .failure => |failure| Value.ErrorUnion{ .failure = if (types.error_set) |error_set|
                        try self.coerce(error_set, failure) orelse return null
                    else
                        failure },
                };
                return @as(?Type, try Value.create(analyser, destination, .{ .error_union = coerced }));
            }
            if (!try self.isErrorUnionValue(value)) {
                if (self.isErrorValue(value)) {
                    const failure = if (types.error_set) |error_set|
                        try self.coerce(error_set, value) orelse return null
                    else
                        value;
                    return @as(?Type, try Value.create(analyser, destination, .{
                        .error_union = .{ .failure = failure },
                    }));
                }
                const payload = try self.coerceFromSource(
                    handle,
                    types.payload,
                    value,
                    source_node,
                    declared_array_len,
                    allow_invalid,
                ) orelse return null;
                return @as(?Type, try Value.create(analyser, destination, .{
                    .error_union = .{ .payload = payload },
                }));
            }
        }
        if (self.optionalPayloadType(destination)) |payload_type| {
            if (source_is_unknown) return self.coerce(destination, value);
            if (!try self.isOptionalOrNullValue(value)) {
                const payload = try self.coerceFromSource(
                    handle,
                    payload_type,
                    value,
                    source_node,
                    declared_array_len,
                    allow_invalid,
                ) orelse return null;
                return @as(?Type, try Value.create(analyser, destination, .{ .optional = payload }));
            }
        }
        if (destination.isEnumType(analyser)) {
            if (try analyser.resolveComptimeUnionTagValue(destination, value)) |tag| return tag;
        }
        var buffer: [2]Ast.Node.Index = undefined;
        if (source_node) |node| {
            const literal_node = unwrapGroupedSource(tree, node);
            if (tree.nodeTag(literal_node) == .address_of) static_pointer: {
                const pointee_type = destination.constMaterializedPointerChild(analyser) orelse break :static_pointer;
                const operand = unwrapGroupedSource(tree, tree.nodeData(literal_node).node);
                const target = try self.staticPointeeTarget(handle, operand, 0) orelse break :static_pointer;
                const declaration = target.declaration;
                const declaration_node = switch (declaration.decl) {
                    .ast_node => |decl_node| decl_node,
                    else => break :static_pointer,
                };
                const is_static = try declaration.isStatic(self.analyser);
                const pointee = if (is_static and declaration.isConst())
                    try self.staticCaptureValue(handle, operand) orelse
                        return if (allow_invalid) destination.instanceTypeVal(analyser) else null
                else if (target.path.len != 0)
                    try self.evaluateTypedWithContainer(
                        handle,
                        operand,
                        pointee_type,
                        declaration.container_type,
                    ) orelse return if (allow_invalid) destination.instanceTypeVal(analyser) else null
                else switch (declaration.handle.tree.nodeTag(declaration_node)) {
                    .fn_decl => try self.evaluateTypedWithContainer(
                        handle,
                        operand,
                        pointee_type,
                        declaration.container_type,
                    ) orelse
                        return if (allow_invalid) destination.instanceTypeVal(analyser) else null,
                    .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => blk: {
                        if (!declaration.isConst()) break :static_pointer;
                        if (!is_static) {
                            break :blk self.bindings.get(.{
                                .handle = declaration.handle,
                                .token = declaration.nameToken(),
                            }) orelse break :static_pointer;
                        }
                        const variable = declaration.handle.tree.fullVarDecl(declaration_node).?;
                        const initializer = variable.ast.init_node.unwrap() orelse break :static_pointer;
                        break :blk try self.evaluateTypedWithContainer(
                            declaration.handle,
                            initializer,
                            pointee_type,
                            declaration.container_type,
                        ) orelse
                            return if (allow_invalid) destination.instanceTypeVal(analyser) else null;
                    },
                    else => break :static_pointer,
                };
                return @as(?Type, try Value.create(analyser, destination, .{ .pointee = .{
                    .value = pointee,
                    .source = .of(declaration_node, declaration.handle),
                    .container_type = declaration.container_type,
                    .path = target.path,
                    .is_static = is_static,
                    .root_value = if (is_static) null else self.bindings.get(.{
                        .handle = declaration.handle,
                        .token = declaration.nameToken(),
                    }),
                } }));
            }
            if (tree.nodeTag(literal_node) == .address_of) aggregate_pointer: {
                const pointee = destination.constAggregatePointerChild(analyser) orelse break :aggregate_pointer;
                const operand = unwrapGroupedSource(tree, tree.nodeData(literal_node).node);
                const literal = tree.fullStructInit(&buffer, operand) orelse break :aggregate_pointer;
                if (literal.ast.type_expr != .none) break :aggregate_pointer;
                const pointee_value = try self.evaluateTypedExpression(handle, operand, pointee) orelse
                    return if (allow_invalid) destination.instanceTypeVal(analyser) else null;
                const fields = Value.fieldEntries(pointee_value) orelse
                    return if (allow_invalid) destination.instanceTypeVal(analyser) else null;
                return @as(?Type, try Value.create(analyser, destination, .{ .fields = fields }));
            }
            if (tree.nodeTag(literal_node) == .address_of and
                destination.isConstSequencePointerType(analyser))
            {
                const operand = unwrapGroupedSource(tree, tree.nodeData(literal_node).node);
                if (tree.fullArrayInit(&buffer, operand)) |literal| {
                    if (literal.ast.type_expr == .none) {
                        if (destination.sequencePointerLength(analyser)) |len| {
                            if (literal.ast.elements.len != len)
                                return if (allow_invalid) destination.instanceTypeVal(analyser) else null;
                        }
                        if (literal.ast.elements.len > self.budget.steps)
                            return if (allow_invalid) destination.instanceTypeVal(analyser) else null;
                        const items = try analyser.arena.alloc(Type, literal.ast.elements.len);
                        for (literal.ast.elements, items, 0..) |item_node, *item, index| {
                            const element_type = try self.assignmentChildType(destination, .{ .index = index }) orelse
                                return null;
                            item.* = try self.evaluateTypedExpression(handle, item_node, element_type) orelse
                                if (allow_invalid)
                                    try element_type.instanceTypeVal(analyser) orelse return null
                                else
                                    return null;
                        }
                        return @as(?Type, try Value.create(analyser, destination, .{ .array = items }));
                    }
                }
            }
            if (tree.nodeTag(literal_node) == .address_of) temporary_pointer: {
                const pointer_type = try destination.instanceTypeVal(analyser) orelse break :temporary_pointer;
                if (pointer_type.pointerSize(analyser) != .one) break :temporary_pointer;
                const operand = unwrapGroupedSource(tree, tree.nodeData(literal_node).node);
                const captured = try self.captureOperand(handle, operand, 0) orelse break :temporary_pointer;
                const target = captured.target orelse
                    if (Value.isKnown(captured.value, analyser, 0) and
                        isTemporaryAddressOperand(tree, operand, 0))
                        self.temporaryCaptureTarget(handle, operand, captured.value)
                    else
                        break :temporary_pointer;
                return @as(?Type, try Value.create(analyser, destination, switch (target) {
                    .reference => |reference| .{ .reference = reference },
                    .pointee => |pointee| .{ .pointee = pointee },
                }));
            }
            if (tree.nodeTag(literal_node) == .enum_literal) {
                if (destination.isEnumType(analyser)) {
                    const tag = try analyser.resolveEnumValueTag(destination, .of(literal_node, handle)) orelse return null;
                    return @as(?Type, try analyser.enumValue(destination, tag));
                }
                if (self.isUnionType(destination) and try analyser.resolveUnionTag(destination) != null) union_tag: {
                    // A literal can also select a container constant such as
                    // CallingConvention.c. Leave those to ordinary coercion.
                    const tag = if (destination.isTaggedUnion())
                        try analyser.resolveEnumValueTag(destination, .of(literal_node, handle)) orelse break :union_tag
                    else
                        try analyser.identifierTokenName(tree, tree.nodeMainToken(literal_node)) orelse break :union_tag;
                    const payload_type = try self.assignmentChildType(destination, .{ .field = tag }) orelse return null;
                    if (payload_type.ipIndex() != .void_type) return null;
                    const fields = try analyser.arena.dupe(Value.Field, &.{.{
                        .name = tag,
                        .value = Type.fromIP(analyser, .void_type, .void_value),
                    }});
                    return @as(?Type, try Value.create(analyser, destination, .{ .fields = fields }));
                }
                if (destination.ipIndex() == .enum_literal_type) {
                    const tag = try analyser.identifierTokenName(tree, tree.nodeMainToken(literal_node)) orelse return null;
                    return @as(?Type, try analyser.enumValue(destination, tag));
                }
            }
            if (tree.fullArrayInit(&buffer, literal_node)) |literal| {
                if (literal.ast.type_expr == .none) {
                    if (declared_array_len orelse self.assignmentAggregateLength(destination)) |len| {
                        if (len > self.budget.steps) return if (allow_invalid) destination.instanceTypeVal(analyser) else null;
                        if (literal.ast.elements.len == len) {
                            if (try self.coerceArrayLiteral(handle, destination, value, literal.ast.elements, allow_invalid)) |result| return result;
                        }
                        return if (allow_invalid) self.unknownArray(destination, len) else null;
                    }
                }
            }
            if (tree.fullStructInit(&buffer, literal_node)) |literal| {
                if (literal.ast.type_expr == .none and literal.ast.fields.len == 0) {
                    if (self.assignmentAggregateLength(destination)) |len| {
                        if (len == 0) return @as(?Type, try Value.create(analyser, destination, .{ .array = &.{} }));
                        return if (allow_invalid and len <= self.budget.steps) self.unknownArray(destination, len) else null;
                    }
                }
                if (literal.ast.type_expr == .none and
                    (destination.isStructType(analyser) or self.isUnionType(destination)))
                {
                    const fields = Value.fieldEntries(value);
                    if (fields != null and (!self.isUnionType(destination) or literal.ast.fields.len == 1)) {
                        if (try self.coerceFieldLiteral(handle, destination, fields.?, literal.ast.fields, allow_invalid)) |result| return result;
                    }
                    return if (allow_invalid) destination.instanceTypeVal(analyser) else null;
                }
            }
        }
        if (declared_array_len) |len| {
            const items = try self.mutableElements(value);
            return if (items != null)
                try self.coerce(destination, value) orelse try self.unknownArray(destination, len)
            else
                try self.unknownArray(destination, len);
        }
        if (destination.isConstSequencePointerType(analyser) and
            !(try value.typeOf(analyser)).eql(destination))
        {
            if (try Value.sequenceAlloc(analyser, value)) |sequence| {
                const coerced = try self.coerce(destination, value) orelse
                    return if (allow_invalid) destination.instanceTypeVal(analyser) else null;
                if (value.data == .comptime_value and
                    value.data.comptime_value.data == .reference and
                    try analyser.resolveBracketAccessType(value, .{ .single = sequence.len }) != null)
                    return coerced;
                return @as(?Type, try Value.create(analyser, destination, .{ .sequence = sequence }));
            }
        }
        return if (allow_invalid) self.coerceAssignmentTo(destination, value) else self.coerce(destination, value);
    }

    fn writeReference(
        self: *Interpreter,
        handle: *Handle,
        target: *Value.Reference,
        value: Type,
        source_node: ?Ast.Node.Index,
    ) Error!bool {
        return self.writeReferenceInner(handle, target, value, source_node, false);
    }

    /// The caller guarantees `value` already has the destination leaf type,
    /// as compound assignments do for the result of their binary operation.
    fn writeReferenceAlreadyTyped(
        self: *Interpreter,
        handle: *Handle,
        target: *Value.Reference,
        value: Type,
        source_node: ?Ast.Node.Index,
    ) Error!bool {
        return self.writeReferenceInner(handle, target, value, source_node, true);
    }

    /// Write an already-typed value to a single field whose position is known.
    /// Falls back to the general path when the container is not a generated
    /// struct or the position does not fit the current storage.
    fn writeReferenceAtField(
        self: *Interpreter,
        handle: *Handle,
        target: ?*Value.Reference,
        storage: *Value.Cell,
        fallback_node: Ast.Node.Index,
        field_name: []const u8,
        position: usize,
        value: Type,
    ) Error!bool {
        const stored = storage.value;
        var destination_buffer: Type = undefined;
        const destination: *const Type = if (stored.data == .comptime_value)
            &stored.data.comptime_value.ty
        else blk: {
            destination_buffer = try stored.typeOf(self.analyser);
            break :blk &destination_buffer;
        };
        if (self.generatedFieldInfoAt(destination, stored, field_name, position)) |info| {
            if (info.is_comptime) {
                const default = info.default_value orelse return false;
                return value.eql(default);
            }
        } else {
            // Source-declared structs still need the comptime-field check, but
            // the position is enough for the write itself.
            if (try self.containerHasComptimeFields(destination)) {
                if (try self.comptimeFieldDefault(destination.*, field_name)) |default| {
                    return value.eql(default);
                }
            }
        }
        if (try storage.writePathIndex(self.analyser, position, value)) return true;
        const reference = target orelse try self.referenceForNode(handle, fallback_node) orelse return false;
        return self.writeReferenceAlreadyTyped(handle, reference, value, null);
    }

    /// When the aggregate shares the generated container's field index its
    /// field order matches the declaration order, so the position alone
    /// identifies the field metadata.
    fn generatedFieldInfoAt(
        self: *Interpreter,
        destination: *const Type,
        stored: Type,
        field_name: []const u8,
        position: usize,
    ) ?Analyser.GeneratedFieldInfo {
        const type_index = switch (destination.data) {
            .ip_index => |payload| payload.index orelse return null,
            else => return null,
        };
        // Without generated metadata the name lookup below would repeat this
        // same miss, which source structs hit on every write. Wide bodies also
        // write one generated container repeatedly; the memo is validated
        // against the map sizes so later constructors invalidate it.
        const fields_count = self.analyser.generated_struct_fields.count();
        const indexes_count = self.analyser.generated_field_indexes.count();
        var fields: ?[]const Analyser.GeneratedField = null;
        var generated_index: ?*const FieldIndex = null;
        if (self.last_generated_fields) |last| {
            if (last.type_index == type_index and
                last.fields_count == fields_count and
                last.indexes_count == indexes_count)
            {
                fields = last.fields;
                generated_index = last.field_index;
            }
        }
        if (fields == null) {
            fields = self.analyser.generated_struct_fields.get(type_index);
            generated_index = self.analyser.generated_field_indexes.get(type_index) orelse null;
            self.last_generated_fields = .{
                .type_index = type_index,
                .fields_count = fields_count,
                .indexes_count = indexes_count,
                .fields = fields,
                .field_index = generated_index,
            };
        }
        const generated_fields = fields orelse return null;
        const stored_index = if (stored.data == .comptime_value)
            stored.data.comptime_value.field_index
        else
            null;
        if (stored_index != null and stored_index == generated_index and position < generated_fields.len) {
            const field = generated_fields[position];
            return .{
                .ty = field.typeValue(),
                .default_value = field.defaultValue(),
                .is_comptime = field.is_comptime,
            };
        }
        return self.analyser.generatedFieldInfo(destination.*, field_name);
    }

    fn writeReferenceInner(
        self: *Interpreter,
        handle: *Handle,
        target: *Value.Reference,
        value: Type,
        source_node: ?Ast.Node.Index,
        already_typed: bool,
    ) Error!bool {
        const destination = try target.storage.value.typeOf(self.analyser);
        var leaf_type = destination;
        var comptime_field: ?struct { default: Type, ty: Type, path: []const Value.Reference.Access } = null;
        for (target.path, 0..) |access, index| {
            if (access == .field) {
                if (self.analyser.generatedFieldInfo(leaf_type, access.field)) |info| {
                    if (comptime_field == null and info.is_comptime) {
                        if (info.default_value) |default| {
                            comptime_field = .{
                                .default = default,
                                .ty = info.ty,
                                .path = target.path[index + 1 ..],
                            };
                        }
                    }
                    leaf_type = info.ty;
                    continue;
                }
                if (comptime_field == null) {
                    if (try self.comptimeFieldDefault(leaf_type, access.field)) |default| {
                        comptime_field = .{
                            .default = default,
                            .ty = try self.assignmentChildType(leaf_type, access) orelse return false,
                            .path = target.path[index + 1 ..],
                        };
                    }
                }
            }
            leaf_type = try self.assignmentChildType(leaf_type, access) orelse return false;
        }
        const coerced = if (already_typed)
            value
        else
            try self.coerceAssignmentFromSource(handle, leaf_type, value, source_node, null) orelse return false;
        if (comptime_field) |field| {
            const updated = try self.replaceReferenceValue(field.default, field.ty, field.path, coerced) orelse return false;
            return updated.eql(field.default);
        }
        if (target.path.len != 0 and try target.storage.writePath(self.analyser, target.path, coerced)) return true;
        const updated = try self.replaceReferenceValue(target.storage.value, destination, target.path, coerced) orelse return false;
        target.storage.replace(updated);
        return true;
    }

    fn replaceReferenceValue(
        self: *Interpreter,
        current: Type,
        destination: Type,
        path: []const Value.Reference.Access,
        value: Type,
    ) Error!?Type {
        if (path.len == 0) return value;
        const analyser = self.analyser;
        const child_destination = try self.assignmentChildType(destination, path[0]) orelse return null;
        switch (path[0]) {
            .index, .tuple_index => |index| {
                const items = try self.mutableElements(current) orelse materialize: {
                    const len = self.assignmentAggregateLength(destination) orelse return null;
                    if (index >= len or len > self.budget.steps) return null;
                    const items = try analyser.arena.alloc(Type, len);
                    for (items, 0..) |*item, i| {
                        item.* = try analyser.resolveBracketAccessType(current, .{ .single = i }) orelse return null;
                    }
                    break :materialize items;
                };
                if (index >= items.len) return null;
                const updated = try analyser.arena.dupe(Type, items);
                updated[index] = try self.replaceReferenceValue(items[index], child_destination, path[1..], value) orelse return null;
                return try Value.create(analyser, destination, .{ .array = updated });
            },
            .field => |field_name| {
                const old_value = try analyser.resolveFieldAccess(current, field_name) orelse return null;
                const new_value = try self.replaceReferenceValue(old_value, child_destination, path[1..], value) orelse return null;
                const fields = Value.fieldEntries(current) orelse &.{};
                const shared_index = if (current.data == .comptime_value) current.data.comptime_value.field_index else null;
                const updated = try analyser.arena.dupe(Value.Field, fields);
                for (updated) |*field| {
                    if (!std.mem.eql(u8, field.name, field_name)) continue;
                    field.value = new_value;
                    // Names and order are unchanged, so the index stays valid.
                    return try Value.createSharingIndex(analyser, destination, .{ .fields = updated }, shared_index);
                }
                if (!destination.isStructType(analyser)) return null;
                if (try analyser.lookupSymbolContainer(try destination.instanceUnchecked(analyser), field_name, .field) == null) return null;
                const extended = try analyser.arena.alloc(Value.Field, fields.len + 1);
                @memcpy(extended[0..fields.len], fields);
                extended[fields.len] = .{ .name = field_name, .value = new_value };
                return try Value.create(analyser, destination, .{ .fields = extended });
            },
            .optional_payload => {
                const old_value = try analyser.resolveOptionalUnwrap(current) orelse return null;
                const new_value = try self.replaceReferenceValue(old_value, child_destination, path[1..], value) orelse return null;
                return try Value.create(analyser, destination, .{ .optional = new_value });
            },
            .error_union_payload => {
                const old_value = switch (try self.errorUnionValue(current) orelse return null) {
                    .payload => |payload| payload,
                    .failure => return null,
                };
                const new_value = try self.replaceReferenceValue(old_value, child_destination, path[1..], value) orelse return null;
                return try Value.create(analyser, destination, .{ .error_union = .{ .payload = new_value } });
            },
        }
    }

    /// TypeOf saves the condition before executing explicit comptime operands
    /// in its selected branch. Read that snapshot and bind its payload here.
    pub fn evaluateTypeOfIfCondition(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?bool {
        const branch = ast.fullIf(&handle.tree, node).?;
        return self.conditionValue(handle, branch.ast.cond_expr, branch.payload_token, branch.error_token);
    }

    fn conditionValue(
        self: *Interpreter,
        handle: *Handle,
        condition: Ast.Node.Index,
        payload_token: ?Ast.TokenIndex,
        error_token: ?Ast.TokenIndex,
    ) Error!?bool {
        if (payload_token == null and error_token == null)
            return self.boolValue(try self.eval(handle, condition) orelse return null);
        const capture_by_ref = if (payload_token) |token| handle.tree.tokenTag(token) == .asterisk else false;
        const operand: CaptureOperand = if (capture_by_ref)
            try self.captureOperand(handle, condition, 0) orelse return null
        else
            .{ .value = try self.eval(handle, condition) orelse return null, .target = null };
        const value = operand.value;
        const capture_target = operand.target orelse
            if (capture_by_ref and Value.isKnown(value, self.analyser, 0))
                self.temporaryCaptureTarget(handle, condition, value)
            else
                null;
        if (error_token) |failure_token| {
            return switch (try self.errorUnionValue(value) orelse return null) {
                .failure => |failure| failure: {
                    try self.bind(handle, failure_token, failure);
                    break :failure false;
                },
                .payload => |payload| success: {
                    if (payload_token) |payload_capture| {
                        const captured = if (capture_by_ref)
                            try self.captureTargetPointer(
                                capture_target orelse return null,
                                payload,
                                .error_union_payload,
                            ) orelse return null
                        else
                            payload;
                        try self.bind(handle, payload_capture + @intFromBool(capture_by_ref), captured);
                    }
                    break :success true;
                },
            };
        }
        const payload = switch (try self.optionalValue(value) orelse return null) {
            .absent => return false,
            .payload => |payload| payload,
        };
        const captured = if (capture_by_ref)
            try self.captureTargetPointer(
                capture_target orelse return null,
                payload,
                .optional_payload,
            ) orelse return null
        else
            payload;
        const token = payload_token.?;
        try self.bind(handle, token + @intFromBool(capture_by_ref), captured);
        return true;
    }

    fn staticCaptureValue(self: *Interpreter, handle: *Handle, condition: Ast.Node.Index) Error!?Type {
        return self.staticCaptureValueDepth(handle, condition, 0);
    }

    fn staticSequenceValue(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?Type {
        const target = try self.staticPointeeTarget(handle, node, 0) orelse return null;
        if (!target.declaration.isConst() or !try target.declaration.isStatic(self.analyser)) return null;
        const value = try self.staticCaptureValue(handle, node) orelse return null;
        if (try Value.sequenceAlloc(self.analyser, value)) |sequence|
            if (sequence.origin != null) return value;
        const declaration_node = switch (target.declaration.decl) {
            .ast_node => |declaration| declaration,
            else => return null,
        };
        const origin: Value.Pointee = .{
            .value = value,
            .source = .of(declaration_node, target.declaration.handle),
            .container_type = target.declaration.container_type,
            .path = target.path,
            .is_static = true,
        };
        const pointer = try self.analyser.resolveAddressOf(true, value);
        const pointee = try Value.create(
            self.analyser,
            try pointer.typeOf(self.analyser),
            .{ .pointee = origin },
        );
        const sequence = try Value.sequenceAlloc(self.analyser, pointee) orelse return null;
        return @as(?Type, try Value.create(self.analyser, try value.typeOf(self.analyser), .{ .sequence = sequence }));
    }

    fn staticCaptureValueDepth(
        self: *Interpreter,
        handle: *Handle,
        condition: Ast.Node.Index,
        depth: u8,
    ) Error!?Type {
        if (depth == 128) return null;
        const unwrapped = unwrapGroupedSource(&handle.tree, condition);
        if (handle.tree.nodeTag(unwrapped) == .slice or
            handle.tree.nodeTag(unwrapped) == .slice_open or
            handle.tree.nodeTag(unwrapped) == .slice_sentinel)
        {
            const operand = try self.captureOperand(handle, unwrapped, depth + 1) orelse return null;
            return operand.value;
        }
        const target = try self.staticPointeeTarget(handle, condition, 0) orelse return null;
        if (!target.declaration.isConst() or !try target.declaration.isStatic(self.analyser)) return null;
        const declaration_node = switch (target.declaration.decl) {
            .ast_node => |node| node,
            else => return null,
        };
        const variable = target.declaration.handle.tree.fullVarDecl(declaration_node) orelse return null;
        const initializer = variable.ast.init_node.unwrap() orelse return null;
        const declaration_value = try target.declaration.resolveType(self.analyser) orelse return null;
        const destination = try declaration_value.typeOf(self.analyser);
        const root_value = if (try self.staticCaptureValueDepth(target.declaration.handle, initializer, depth + 1)) |value|
            try self.coerceAssignmentFromSource(
                target.declaration.handle,
                destination,
                value,
                initializer,
                null,
            ) orelse return null
        else
            try self.evaluateTypedWithContainer(
                target.declaration.handle,
                initializer,
                destination,
                target.declaration.container_type,
            ) orelse return null;
        return self.readValuePath(root_value, target.path);
    }

    fn readValuePath(
        self: *Interpreter,
        value: Type,
        path: []const Value.Reference.Access,
    ) Error!?Type {
        var current = value;
        for (path) |access| {
            current = switch (access) {
                .index => |index| blk: {
                    const items = try self.mutableElements(current) orelse
                        break :blk try self.analyser.resolveBracketAccessType(current, .{ .single = index }) orelse return null;
                    if (index < items.len) break :blk items[index];
                    if (index > items.len) return null;
                    break :blk try self.analyser.resolveBracketAccessType(current, .{ .single = index }) orelse return null;
                },
                .tuple_index => |index| blk: {
                    const items = try self.mutableElements(current) orelse return null;
                    if (index >= items.len) return null;
                    break :blk items[index];
                },
                .field => |name| try self.analyser.resolveFieldAccess(current, name) orelse return null,
                .optional_payload => try self.analyser.resolveOptionalUnwrap(current) orelse return null,
                .error_union_payload => switch (try self.errorUnionValue(current) orelse return null) {
                    .payload => |payload| payload,
                    .failure => return null,
                },
            };
        }
        return current;
    }

    fn sequenceElementPointer(self: *Interpreter, value: Type, index: usize) Error!?Type {
        const sequence = try Value.sequenceAlloc(self.analyser, value) orelse return null;
        if (index > sequence.len or !sequence.elements_valid) return null;
        const offset = std.math.add(usize, sequence.offset, index) catch return null;
        const item = if (index < sequence.len)
            sequence.backing[offset]
        else
            try self.analyser.resolveBracketAccessType(value, .{ .single = index }) orelse return null;
        const pointer = try self.analyser.resolveAddressOf(true, item);
        if (index == sequence.len and
            value.data == .comptime_value and
            value.data.comptime_value.data == .reference)
        {
            const reference = try self.extendReference(
                value.data.comptime_value.data.reference,
                .{ .index = offset },
            );
            return @as(?Type, try Value.create(
                self.analyser,
                try pointer.typeOf(self.analyser),
                .{ .reference = reference },
            ));
        }
        if (sequence.origin) |origin| {
            const path = try self.analyser.arena.alloc(Value.Reference.Access, origin.path.len + 1);
            @memcpy(path[0..origin.path.len], origin.path);
            path[origin.path.len] = try self.aggregateIndexAccess(origin.value, offset);
            return @as(?Type, try Value.create(self.analyser, try pointer.typeOf(self.analyser), .{ .pointee = .{
                .value = item,
                .source = origin.source,
                .container_type = origin.container_type,
                .path = path,
                .is_static = origin.is_static,
                .root_value = origin.root_value,
                .temporary_value = origin.temporary_value,
            } }));
        }
        if (index == sequence.len) return null;
        return @as(?Type, try Value.create(self.analyser, try pointer.typeOf(self.analyser), .{ .sequence = .{
            .backing = sequence.backing,
            .offset = offset,
            .len = 1,
            .elements_valid = true,
        } }));
    }

    fn deref(self: *Interpreter, value: Type) Error!?Type {
        if (value.data == .comptime_value and value.data.comptime_value.data == .reference)
            return self.readReference(value.data.comptime_value.data.reference);
        return value;
    }

    fn optionalValue(self: *Interpreter, value: Type) Error!?OptionalValue {
        const resolved = try self.deref(value) orelse return null;
        if (resolved.data == .type_info_value) {
            if (try self.analyser.resolveOptionalUnwrap(resolved)) |payload| return .{ .payload = payload };
            if (self.analyser.knownOptionalNull(resolved) orelse false) return .absent;
            return null;
        }
        if (resolved.data == .comptime_value) {
            return switch (resolved.data.comptime_value.data) {
                .optional => |payload| if (payload) |item| .{ .payload = item } else .absent,
                else => null,
            };
        }
        const payload = switch (resolved.data) {
            .ip_index => |payload| payload,
            else => return null,
        };
        const index = payload.index orelse return null;
        return switch (self.analyser.ip.indexToKey(index)) {
            .null_value => .absent,
            .simple_value => |simple| if (simple == .null_value) .absent else null,
            .optional_value => |optional| .{
                .payload = Type.fromIP(self.analyser, self.analyser.ip.typeOf(optional.val), optional.val),
            },
            else => null,
        };
    }

    fn boolValue(self: *Interpreter, value: Type) Error!?bool {
        const resolved = try self.deref(value) orelse return null;
        const index = resolved.ipIndex() orelse return null;
        return switch (index) {
            .bool_false => false,
            .bool_true => true,
            else => null,
        };
    }

    fn mutableElements(self: *Interpreter, value: Type) Error!?[]const Type {
        if (Value.elements(value)) |items| return items;
        const payload = switch (value.data) {
            .ip_index => |payload| payload,
            else => return null,
        };
        const type_key = self.analyser.ip.indexToKey(payload.type);
        switch (type_key) {
            .array_type, .vector_type, .tuple_type => {},
            else => return null,
        }
        const values = if (payload.index) |value_index| blk: {
            const aggregate = switch (self.analyser.ip.indexToKey(value_index)) {
                .aggregate => |aggregate| aggregate,
                else => return null,
            };
            if (aggregate.ty != payload.type) return null;
            break :blk aggregate.values;
        } else switch (type_key) {
            .tuple_type => |tuple| tuple.values,
            else => return null,
        };
        const items = try self.analyser.arena.alloc(Type, values.len);
        for (items, 0..) |*item, index| {
            const item_index = values.at(@intCast(index), self.analyser.ip);
            if (item_index == .none or self.analyser.ip.isUndefined(item_index) or self.analyser.ip.isUnknown(item_index)) return null;
            item.* = Type.fromIP(self.analyser, self.analyser.ip.typeOf(item_index), item_index);
        }
        return items;
    }

    const FixedArrayInfo = struct {
        array_type: Type,
        element_type: Type,
        len: usize,
    };

    const ArraySliceRegion = struct {
        target: CaptureTarget,
        array_type: Type,
        element_type: Type,
        start: usize,
        end: usize,
    };

    const ArrayCopyOperand = struct {
        region: ArraySliceRegion,
        provided_len: ?usize,
        capacity_end: usize,
    };

    const DirectArrayPointerCast = struct {
        type_node: Ast.Node.Index,
        array_node: Ast.Node.Index,
    };

    const LocalArraySlice = struct {
        handle: *Handle,
        initializer: Ast.Node.Index,
        pointer_type: Type,
    };

    fn fixedArrayInfo(self: *Interpreter, array_type: Type) ?FixedArrayInfo {
        if (!array_type.is_type_val) return null;
        return switch (array_type.data) {
            .array => |array| .{
                .array_type = array_type,
                .element_type = array.elem_ty.*,
                .len = std.math.cast(usize, array.elem_count orelse return null) orelse return null,
            },
            .ip_index => |payload| switch (self.analyser.ip.indexToKey(payload.index orelse return null)) {
                .array_type => |array| .{
                    .array_type = array_type,
                    .element_type = Type.fromIP(self.analyser, .type_type, array.child),
                    .len = std.math.cast(usize, array.len) orelse return null,
                },
                else => null,
            },
            else => null,
        };
    }

    fn stringArrayRegion(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        value: Type,
    ) Error!?ArraySliceRegion {
        if (value.data != .string_value) return null;
        const bytes = value.data.string_value.bytes;
        if (bytes.len > self.budget.steps) return null;
        const array_type = Type.fromIP(self.analyser, .type_type, try self.analyser.ip.get(.{ .array_type = .{
            .len = bytes.len,
            .child = .u8_type,
            .sentinel = .zero_u8,
        } }));
        const element_type = Type.fromIP(self.analyser, .type_type, .u8_type);
        const items = try self.analyser.arena.alloc(Type, bytes.len);
        for (bytes, items) |byte, *item| {
            const index = try self.analyser.ip.get(.{ .int_u64_value = .{
                .ty = .u8_type,
                .int = byte,
            } });
            item.* = Type.fromIP(self.analyser, .u8_type, index);
        }
        const current = try Value.create(self.analyser, array_type, .{ .array = items });
        return .{
            .target = self.temporaryCaptureTarget(handle, node, current),
            .array_type = array_type,
            .element_type = element_type,
            .start = 0,
            .end = bytes.len,
        };
    }

    fn arraySliceRegion(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        require_mutable: bool,
    ) Error!?ArraySliceRegion {
        const tree = &handle.tree;
        const slice = tree.fullSlice(node) orelse return null;
        const operand = try self.captureOperand(handle, slice.ast.sliced, 0) orelse return null;
        const target = operand.target orelse self.captureTargetOrTemporary(handle, slice.ast.sliced, operand) orelse return null;
        if (require_mutable and target != .reference) return null;
        const current = try self.captureAggregateValue(operand.value);
        const info = self.fixedArrayInfo(try current.typeOf(self.analyser)) orelse return null;
        if (info.len > self.budget.steps) return null;
        const start = try self.integer(handle, slice.ast.start) orelse return null;
        const end = if (slice.ast.end.unwrap()) |end_node|
            try self.integer(handle, end_node) orelse return null
        else
            info.len;
        if (start > end or end > info.len) return null;
        const region: ArraySliceRegion = .{
            .target = target,
            .array_type = info.array_type,
            .element_type = info.element_type,
            .start = start,
            .end = end,
        };
        if (!try self.validateArrayRegionSentinel(handle, region, slice.ast.sentinel)) return null;
        return region;
    }

    fn validateArrayRegionSentinel(
        self: *Interpreter,
        handle: *Handle,
        region: ArraySliceRegion,
        sentinel_node: Ast.Node.OptionalIndex,
    ) Error!bool {
        const node = sentinel_node.unwrap() orelse return true;
        const sentinel = try self.evaluateTypedExpression(handle, node, region.element_type) orelse return false;
        const current = switch (region.target) {
            .reference => |reference| try self.readReference(reference) orelse return false,
            .pointee => |pointee| pointee.value,
        };
        const boundary = try self.analyser.resolveBracketAccessType(current, .{ .single = region.end }) orelse return false;
        const equality = try self.analyser.resolveComptimeComparisonValue(
            .equal_equal,
            boundary,
            sentinel,
        ) orelse return false;
        return try self.boolValue(equality) orelse false;
    }

    fn arraySliceRegionItems(self: *Interpreter, region: ArraySliceRegion) Error!?[]const Type {
        const current = switch (region.target) {
            .reference => |reference| try self.readReference(reference) orelse return null,
            .pointee => |pointee| pointee.value,
        };
        const info = self.fixedArrayInfo(try current.typeOf(self.analyser)) orelse return null;
        if (!info.array_type.eql(region.array_type)) return null;
        const items = try self.mutableElements(current) orelse unknown: {
            const unknown_items = try self.analyser.arena.alloc(Type, info.len);
            for (unknown_items) |*item| {
                item.* = try info.element_type.instanceTypeVal(self.analyser) orelse return null;
            }
            break :unknown unknown_items;
        };
        return if (items.len == info.len) items else null;
    }

    fn directArraySlicePointer(tree: *const Ast, node: Ast.Node.Index) ?Ast.Node.Index {
        const unwrapped = unwrapGroupedSource(tree, node);
        if (tree.nodeTag(unwrapped) != .field_access) return null;
        const base, const field_token = tree.nodeData(unwrapped).node_and_token;
        if (!std.mem.eql(u8, offsets.identifierTokenToNameSlice(tree, field_token), "ptr")) return null;
        const slice_node = unwrapGroupedSource(tree, base);
        return switch (tree.nodeTag(slice_node)) {
            .slice, .slice_open, .slice_sentinel => slice_node,
            else => null,
        };
    }

    fn directArrayPointerCast(tree: *const Ast, node: Ast.Node.Index) ?DirectArrayPointerCast {
        const unwrapped = unwrapGroupedSource(tree, node);
        if (!ast.isBuiltinCall(tree, unwrapped) or
            !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(unwrapped)), "@as")) return null;
        var as_buffer: [2]Ast.Node.Index = undefined;
        const as_params = tree.builtinCallParams(&as_buffer, unwrapped).?;
        if (as_params.len != 2) return null;
        const pointer_type = ast.fullPtrType(tree, unwrapGroupedSource(tree, as_params[0])) orelse return null;
        if (pointer_type.size != .many and pointer_type.size != .c) return null;
        const operand_node = unwrapGroupedSource(tree, as_params[1]);
        const address_node = if (ast.isBuiltinCall(tree, operand_node) and
            std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(operand_node)), "@ptrCast"))
        address: {
            var cast_buffer: [2]Ast.Node.Index = undefined;
            const cast_params = tree.builtinCallParams(&cast_buffer, operand_node).?;
            if (cast_params.len != 1) return null;
            break :address unwrapGroupedSource(tree, cast_params[0]);
        } else operand_node;
        if (tree.nodeTag(address_node) != .address_of) return null;
        return .{
            .type_node = as_params[0],
            .array_node = tree.nodeData(address_node).node,
        };
    }

    fn directArrayPointerCastRegion(
        self: *Interpreter,
        handle: *Handle,
        pointer: DirectArrayPointerCast,
        require_mutable: bool,
    ) Error!?ArraySliceRegion {
        const pointer_type = try self.eval(handle, pointer.type_node) orelse return null;
        if (!pointer_type.is_type_val or
            (require_mutable and pointer_type.isConstPointerType(self.analyser))) return null;
        const pointer_info = pointer_type.numericPointerArithmeticInfo(self.analyser) orelse return null;
        if (pointer_info.size != .many and pointer_info.size != .c) return null;
        const operand = try self.captureOperand(handle, pointer.array_node, 0) orelse return null;
        const target = operand.target orelse self.captureTargetOrTemporary(handle, pointer.array_node, operand) orelse return null;
        if (require_mutable and target != .reference) return null;
        const current = try self.captureAggregateValue(operand.value);
        const info = self.fixedArrayInfo(try current.typeOf(self.analyser)) orelse return null;
        if (info.len > self.budget.steps or
            !info.element_type.eql(pointer_info.element_type)) return null;
        return .{
            .target = target,
            .array_type = info.array_type,
            .element_type = info.element_type,
            .start = 0,
            .end = info.len,
        };
    }

    fn directArrayPointerCastSliceRegion(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        require_mutable: bool,
    ) Error!?ArraySliceRegion {
        const slice = handle.tree.fullSlice(node) orelse return null;
        const pointer = directArrayPointerCast(&handle.tree, slice.ast.sliced) orelse return null;
        var region = try self.directArrayPointerCastRegion(handle, pointer, require_mutable) orelse return null;
        const start = try self.integer(handle, slice.ast.start) orelse return null;
        const end = try self.integer(handle, slice.ast.end.unwrap() orelse return null) orelse return null;
        if (start > end or end > region.end) return null;
        region.start = start;
        region.end = end;
        if (!try self.validateArrayRegionSentinel(handle, region, slice.ast.sentinel)) return null;
        return region;
    }

    fn directArrayPointerCastSlice(tree: *const Ast, node: Ast.Node.Index) bool {
        const unwrapped = unwrapGroupedSource(tree, node);
        return switch (tree.nodeTag(unwrapped)) {
            .slice, .slice_open, .slice_sentinel => directArrayPointerCast(tree, tree.fullSlice(unwrapped).?.ast.sliced) != null,
            else => false,
        };
    }

    fn localArraySlice(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
    ) Error!?LocalArraySlice {
        const tree = &handle.tree;
        const unwrapped = unwrapGroupedSource(tree, node);
        if (tree.nodeTag(unwrapped) != .identifier) return null;
        const name = offsets.identifierTokenToNameSlice(tree, tree.nodeMainToken(unwrapped));
        const declaration = try self.analyser.lookupSymbolGlobal(handle, name, tree.tokenStart(tree.nodeMainToken(unwrapped))) orelse return null;
        if (!declaration.isConst() or try declaration.isStatic(self.analyser)) return null;
        const declaration_node = switch (declaration.decl) {
            .ast_node => |decl_node| decl_node,
            else => return null,
        };
        const variable = declaration.handle.tree.fullVarDecl(declaration_node) orelse return null;
        const declaration_value = try declaration.resolveType(self.analyser) orelse return null;
        const pointer_type = try declaration_value.typeOf(self.analyser);
        const initializer = unwrapGroupedSource(
            &declaration.handle.tree,
            variable.ast.init_node.unwrap() orelse return null,
        );
        const pointer_size = (try pointer_type.instanceUnchecked(self.analyser)).pointerSize(self.analyser) orelse return null;
        if (pointer_size != .slice and
            declaration.handle.tree.nodeTag(initializer) != .slice and
            declaration.handle.tree.nodeTag(initializer) != .slice_open) return null;
        return .{
            .handle = declaration.handle,
            .initializer = initializer,
            .pointer_type = pointer_type,
        };
    }

    fn localArraySliceRegion(
        self: *Interpreter,
        local: LocalArraySlice,
        pointer: Type,
        require_mutable: bool,
    ) Error!?ArraySliceRegion {
        const declared_size = (try local.pointer_type.instanceUnchecked(self.analyser)).pointerSize(self.analyser) orelse return null;
        if (declared_size == .slice and require_mutable and local.pointer_type.isConstPointerType(self.analyser)) return null;
        const tree = &local.handle.tree;
        const region: ArraySliceRegion = switch (tree.nodeTag(local.initializer)) {
            .slice, .slice_open => slice: {
                const slice = tree.fullSlice(local.initializer).?;
                if (!isLiteralIntegerExpression(tree, slice.ast.start) or
                    !isStableArrayStorageExpression(tree, slice.ast.sliced, 0)) return null;
                const operand = try self.captureOperand(local.handle, slice.ast.sliced, 0) orelse return null;
                const target = operand.target orelse return null;
                if (require_mutable and target != .reference) return null;
                const current = try self.captureAggregateValue(operand.value);
                const info = self.fixedArrayInfo(try current.typeOf(self.analyser)) orelse return null;
                const start = try self.integer(local.handle, slice.ast.start) orelse return null;
                const items = Value.elements(pointer) orelse return null;
                if (start > info.len or items.len > info.len - start) return null;
                break :slice .{
                    .target = target,
                    .array_type = info.array_type,
                    .element_type = info.element_type,
                    .start = start,
                    .end = start + items.len,
                };
            },
            .address_of => address: {
                const operand = tree.nodeData(local.initializer).node;
                if (!isStableArrayStorageExpression(tree, operand, 0)) return null;
                break :address try self.fixedArrayRegion(local.handle, local.initializer, require_mutable) orelse return null;
            },
            .string_literal, .multiline_string_literal => try self.fixedArrayRegion(local.handle, local.initializer, require_mutable) orelse return null,
            else => return null,
        };
        if (Value.elements(pointer)) |items|
            if (items.len != region.end - region.start) return null;
        const element_type = local.pointer_type.sequencePointerElementType(self.analyser) orelse return null;
        if (!element_type.eql(region.element_type)) return null;
        return region;
    }

    fn isLiteralIntegerExpression(tree: *const Ast, node: Ast.Node.Index) bool {
        return tree.nodeTag(unwrapGroupedSource(tree, node)) == .number_literal;
    }

    fn isStableArrayStorageExpression(tree: *const Ast, node: Ast.Node.Index, depth: u8) bool {
        if (depth == 128) return false;
        const unwrapped = unwrapGroupedSource(tree, node);
        return switch (tree.nodeTag(unwrapped)) {
            .identifier => true,
            .field_access => isStableArrayStorageExpression(tree, tree.nodeData(unwrapped).node_and_token[0], depth + 1),
            .array_access => blk: {
                const base, const index = tree.nodeData(unwrapped).node_and_node;
                break :blk isStableArrayStorageExpression(tree, base, depth + 1) and
                    isLiteralIntegerExpression(tree, index);
            },
            else => false,
        };
    }

    fn fixedArrayRegion(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        require_mutable: bool,
    ) Error!?ArraySliceRegion {
        const unwrapped = unwrapGroupedSource(&handle.tree, node);
        if (directArrayPointerCastSlice(&handle.tree, unwrapped))
            return self.directArrayPointerCastSliceRegion(handle, unwrapped, require_mutable);
        if (handle.tree.nodeTag(unwrapped) == .slice or
            handle.tree.nodeTag(unwrapped) == .slice_open or
            handle.tree.nodeTag(unwrapped) == .slice_sentinel)
        {
            return self.arraySliceRegion(handle, unwrapped, require_mutable);
        }
        const pointer = try self.evalPreservingPointerIdentity(handle, node) orelse return null;
        if (!require_mutable)
            if (try self.stringArrayRegion(handle, node, pointer)) |region| return region;
        if (pointer.data != .comptime_value) return null;
        if (try self.localArraySlice(handle, unwrapped)) |local| {
            if (try self.localArraySliceRegion(local, pointer, require_mutable)) |region| return region;
            if (!require_mutable) {
                const tree = &local.handle.tree;
                if (tree.nodeTag(local.initializer) != .address_of) return null;
                const operand = unwrapGroupedSource(tree, tree.nodeData(local.initializer).node);
                var literal_buffer: [2]Ast.Node.Index = undefined;
                const literal = tree.fullArrayInit(&literal_buffer, operand) orelse return null;
                if (literal.ast.type_expr != .none) return null;
                const elements = Value.elements(pointer) orelse return null;
                const element_type = local.pointer_type.sequencePointerElementType(self.analyser) orelse return null;
                const array_type = Type.fromIP(self.analyser, .type_type, try self.analyser.ip.get(.{ .array_type = .{
                    .len = elements.len,
                    .child = element_type.ipIndex() orelse return null,
                } }));
                const current = try Value.create(self.analyser, array_type, .{ .array = elements });
                return .{
                    .target = self.temporaryCaptureTarget(handle, node, current),
                    .array_type = array_type,
                    .element_type = element_type,
                    .start = 0,
                    .end = elements.len,
                };
            }
            return null;
        }
        const pointer_type = pointer.data.comptime_value.ty;
        const pointer_size = (try pointer_type.instanceUnchecked(self.analyser)).pointerSize(self.analyser) orelse return null;
        if (pointer_size != .one and pointer_size != .slice) return null;
        if (pointer_size == .slice and require_mutable and pointer_type.isConstPointerType(self.analyser)) return null;
        const captured: struct { target: CaptureTarget, current: Type } = switch (pointer.data.comptime_value.data) {
            .reference => |reference| .{
                .target = .{ .reference = reference },
                .current = (try self.readReference(reference)) orelse return null,
            },
            .pointee => |pointee| if (require_mutable) return null else .{
                .target = .{ .pointee = pointee },
                .current = pointee.value,
            },
            .sequence => if (require_mutable) return null else temporary: {
                const value = try self.analyser.resolveDerefType(pointer) orelse return null;
                break :temporary .{
                    .target = self.temporaryCaptureTarget(handle, node, value),
                    .current = value,
                };
            },
            .array => if (require_mutable or pointer_size == .slice) return null else temporary: {
                const value = try self.analyser.resolveDerefType(pointer) orelse return null;
                break :temporary .{
                    .target = self.temporaryCaptureTarget(handle, node, value),
                    .current = value,
                };
            },
            else => return null,
        };
        const info = self.fixedArrayInfo(try captured.current.typeOf(self.analyser)) orelse return null;
        if (pointer_size == .slice) {
            const element_type = pointer_type.sequencePointerElementType(self.analyser) orelse return null;
            if (!element_type.eql(info.element_type)) return null;
        }
        if (info.len > self.budget.steps) return null;
        return .{
            .target = captured.target,
            .array_type = info.array_type,
            .element_type = info.element_type,
            .start = 0,
            .end = info.len,
        };
    }

    fn fixedArrayCopyOperand(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        require_mutable: bool,
    ) Error!?ArrayCopyOperand {
        if (directArraySlicePointer(&handle.tree, node)) |slice_node| {
            const region = try self.arraySliceRegion(handle, slice_node, require_mutable) orelse return null;
            const info = self.fixedArrayInfo(region.array_type) orelse return null;
            return .{
                .region = region,
                .provided_len = null,
                .capacity_end = info.len,
            };
        }
        const unwrapped = unwrapGroupedSource(&handle.tree, node);
        if (handle.tree.nodeTag(unwrapped) == .slice or handle.tree.nodeTag(unwrapped) == .slice_open) {
            const slice = handle.tree.fullSlice(unwrapped).?;
            if (directArrayPointerCast(&handle.tree, slice.ast.sliced) != null) {
                const region = try self.directArrayPointerCastSliceRegion(handle, unwrapped, require_mutable) orelse return null;
                return .{
                    .region = region,
                    .provided_len = region.end - region.start,
                    .capacity_end = region.end,
                };
            }
        }
        if (directArrayPointerCast(&handle.tree, unwrapped)) |pointer| {
            const region = try self.directArrayPointerCastRegion(handle, pointer, require_mutable) orelse return null;
            return .{
                .region = region,
                .provided_len = null,
                .capacity_end = region.end,
            };
        }
        const region = try self.fixedArrayRegion(handle, node, require_mutable) orelse return null;
        return .{
            .region = region,
            .provided_len = region.end - region.start,
            .capacity_end = region.end,
        };
    }

    fn arrayCopyRegion(_: *Interpreter, operand: ArrayCopyOperand, len: usize) ?ArraySliceRegion {
        if (operand.region.start > operand.capacity_end or len > operand.capacity_end - operand.region.start) return null;
        var region = operand.region;
        region.end = region.start + len;
        return region;
    }

    fn arraySliceRegionsDisjoint(_: *Interpreter, lhs: ArraySliceRegion, rhs: ArraySliceRegion) ?bool {
        return switch (lhs.target) {
            .reference => |lhs_reference| switch (rhs.target) {
                .reference => |rhs_reference| if (lhs_reference.storage != rhs_reference.storage)
                    true
                else if (!lhs_reference.eql(rhs_reference.*))
                    null
                else
                    lhs.end <= rhs.start or rhs.end <= lhs.start,
                .pointee => |pointee| if (pointee.is_static or pointee.temporary_value != null) true else null,
            },
            .pointee => return null,
        };
    }

    fn captureBindings(self: *Interpreter, value: Type) Error!Type {
        var result = value;
        if (result.data != .container) return result;

        var info = result.data.container;
        if (info.bound_params.count() == 0 and info.display_params.count() == 0 and
            self.bindings.count() == 0 and self.cells.count() == 0) return result;
        if (result.isUnionType() or (result.isStructType(self.analyser) and info.scope_handle.scope != .root)) if (try self.analyser.sourceContainerCaptureTokens(.of(info.scope_handle.toNode(), info.scope_handle.handle))) |tokens| normalize: {
            var bindings: Analyser.TokenToTypeMap = .empty;
            var display_bindings: Analyser.TokenToNodeMap = .empty;
            const loc = offsets.nodeToLoc(&info.scope_handle.handle.tree, info.scope_handle.toNode());
            for (tokens) |key| {
                if (info.display_params.get(key)) |display| try display_bindings.put(self.analyser.arena, key, display);
                const bound = if (self.cells.get(key)) |storage| storage.snapshot() else self.bindings.get(key) orelse info.bound_params.get(key) orelse missing: {
                    // An outer declaration may depend on bindings indirectly.
                    const start = key.handle.tree.tokenStart(key.token);
                    if (key.handle == info.scope_handle.handle and (start < loc.start or start >= loc.end)) break :normalize;
                    break :missing null;
                } orelse continue;
                try bindings.put(self.analyser.arena, key, bound);
            }
            info.bound_params = bindings;
            info.display_params = display_bindings;
            result.data = .{ .container = info };
            return result;
        };
        if (self.bindings.count() == 0 and self.cells.count() == 0) return result;
        var bindings = try info.bound_params.clone(self.analyser.arena);
        for (self.bindings.keys(), self.bindings.values()) |token_handle, bound| {
            try bindings.put(self.analyser.arena, token_handle, bound);
        }
        for (self.cells.keys(), self.cells.values()) |token_handle, storage| {
            try bindings.put(self.analyser.arena, token_handle, storage.snapshot());
        }
        info.bound_params = bindings;
        result.data = .{ .container = info };
        return result;
    }

    fn containsOwnedReference(self: *Interpreter, value: Type, depth: u8) bool {
        if (depth == 128 or value.data != .comptime_value) return depth == 128;
        return switch (value.data.comptime_value.data) {
            .reference => |reference| for (self.cells.values()) |storage| {
                if (reference.storage == storage) break true;
            } else false,
            .pointee => |pointee| self.containsOwnedReference(pointee.value, depth + 1),
            .array => |items| for (items) |item| {
                if (self.containsOwnedReference(item, depth + 1)) break true;
            } else false,
            .sequence => |sequence| for (sequence.backing) |item| {
                if (self.containsOwnedReference(item, depth + 1)) break true;
            } else false,
            .fields => |fields| for (fields) |field| {
                if (self.containsOwnedReference(field.value, depth + 1)) break true;
            } else false,
            .optional => |payload| if (payload) |item| self.containsOwnedReference(item, depth + 1) else false,
            .error_union => |result| switch (result) {
                inline else => |item| self.containsOwnedReference(item, depth + 1),
            },
            .error_code => |error_value| self.containsOwnedReference(error_value, depth + 1),
            .numeric_pointer, .expression => false,
        };
    }

    fn declare(
        self: *Interpreter,
        handle: *Handle,
        decl: Ast.full.VarDecl,
        initial_value: Type,
        initial_node: ?Ast.Node.Index,
        declared_type: ?Type,
    ) Error!bool {
        const analyser = self.analyser;
        const tree = &handle.tree;
        var value = initial_value;
        if (declared_type) |ty| {
            const len = if (tree.fullArrayType(decl.ast.type_node.unwrap().?) != null)
                self.assignmentAggregateLength(ty) orelse return false
            else
                null;
            if (len) |count| if (count > self.budget.steps) return false;
            value = try self.coerceAssignmentFromSource(handle, ty, value, initial_node, len) orelse return false;
        }
        const token = decl.ast.mut_token + 1;
        if (tree.tokenTag(decl.ast.mut_token) == .keyword_var) {
            const storage = try analyser.arena.create(Value.Cell);
            storage.* = .{ .value = value };
            try self.cells.put(analyser.arena, .{ .handle = handle, .token = token }, storage);
            // A `var` redeclared by a loop body gets a fresh cell, so a memo
            // entry that captured the previous cell is no longer valid.
            self.last_cell_decl = null;
        }
        try self.bind(handle, token, value);
        return true;
    }

    fn block(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        destination: ResultLocation,
        preserve_capture_target: bool,
    ) Error!Flow {
        const tree = &handle.tree;
        const old_runtime_safety = self.runtime_safety;
        defer self.runtime_safety = old_runtime_safety;
        const context: BreakContext = .{
            .parent = self.break_context,
            .label = ast.blockLabel(tree, node),
            .destination = destination,
            .is_loop = false,
            .preserve_capture_target = preserve_capture_target,
        };
        self.break_context = &context;
        defer self.break_context = context.parent;
        var buffer: [2]Ast.Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, node) orelse return .unknown;
        var executed_count: usize = 0;
        var has_deferred = false;
        var block_flow: Flow = .next;
        for (statements) |child| {
            executed_count += 1;
            const child_tag = tree.nodeTag(child);
            if (child_tag == .@"defer" or child_tag == .@"errdefer") {
                has_deferred = true;
                continue;
            }
            const flow = try self.statement(handle, child);
            switch (flow) {
                .next => {},
                .stopped => |stopped| {
                    const label_token = ast.blockLabel(tree, node) orelse {
                        block_flow = flow;
                        break;
                    };
                    const target_token = stopped.target orelse {
                        block_flow = flow;
                        break;
                    };
                    block_flow = if (std.mem.eql(u8, tree.tokenSlice(label_token), tree.tokenSlice(target_token)))
                        if (stopped.result) |result| .{ .value = result } else .next
                    else
                        flow;
                    break;
                },
                else => {
                    block_flow = flow;
                    break;
                },
            }
        }
        const failure = switch (block_flow) {
            .returned => |result| if (try self.errorUnionValue(result.value)) |error_union| switch (error_union) {
                .failure => |value| value,
                .payload => null,
            } else null,
            else => null,
        };
        while (has_deferred and executed_count > 0) {
            executed_count -= 1;
            const child = statements[executed_count];
            const deferred = switch (tree.nodeTag(child)) {
                .@"defer" => tree.nodeData(child).node,
                .@"errdefer" => if (failure) |value| blk: {
                    const payload, const expression = tree.nodeData(child).opt_token_and_node;
                    if (payload.unwrap()) |token| try self.bind(handle, token, value);
                    break :blk expression;
                } else continue,
                else => continue,
            };
            if (try self.statement(handle, deferred) != .next) return .unknown;
        }
        return block_flow;
    }

    fn ifTarget(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?BranchTarget {
        const branch = ast.fullIf(&handle.tree, node).?;
        const known = try self.conditionValue(handle, branch.ast.cond_expr, branch.payload_token, branch.error_token) orelse return null;
        return if (known)
            .{ .node = branch.ast.then_expr }
        else if (branch.ast.else_expr.unwrap()) |else_node|
            .{ .node = else_node }
        else
            .none;
    }

    fn switchTarget(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?Ast.Node.Index {
        const tree = &handle.tree;
        const switch_node = tree.switchFull(node);
        const has_pointer_capture = switchHasPointerCapture(tree, switch_node);
        const operand: CaptureOperand = if (has_pointer_capture)
            try self.captureOperand(handle, switch_node.ast.condition, 0) orelse return null
        else
            .{ .value = try self.eval(handle, switch_node.ast.condition) orelse return null, .target = null };
        const capture_target = operand.target orelse
            if (has_pointer_capture and Value.isKnown(operand.value, self.analyser, 0))
                self.temporaryCaptureTarget(handle, switch_node.ast.condition, operand.value)
            else
                null;
        return self.switchTargetForCondition(handle, node, operand.value, capture_target);
    }

    fn switchHasPointerCapture(tree: *const Ast, switch_node: Ast.full.Switch) bool {
        return for (switch_node.ast.cases) |case| {
            if (tree.fullSwitchCase(case).?.payload_token) |token| {
                if (tree.tokenTag(token) == .asterisk) break true;
            }
        } else false;
    }

    fn switchTargetForCondition(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        condition: Type,
        capture_target: ?CaptureTarget,
    ) Error!?Ast.Node.Index {
        const tree = &handle.tree;
        const switch_node = tree.switchFull(node);
        const target = try self.analyser.resolveKnownSwitchTargetFromValue(.of(node, handle), condition) orelse return null;
        for (switch_node.ast.cases) |case| {
            const switch_case = tree.fullSwitchCase(case).?;
            if (switch_case.ast.target_expr != target) continue;
            if (switch_case.payload_token) |payload_token| {
                const capture_by_ref = tree.tokenTag(payload_token) == .asterisk;
                const name_token = payload_token + @intFromBool(capture_by_ref);
                const captured = if (capture_by_ref) captured: {
                    var literal_buffer: [2]Ast.Node.Index = undefined;
                    const aggregate_case = for (switch_case.ast.values) |case_value| {
                        if (tree.fullStructInit(&literal_buffer, case_value) != null or
                            tree.fullArrayInit(&literal_buffer, case_value) != null) break true;
                    } else false;
                    const active_field = if (aggregate_case)
                        null
                    else
                        try self.analyser.resolveKnownUnionFieldName(condition);
                    const has_payload_field = active_field != null and
                        (switch_case.ast.values.len != 0 or switch_case.inline_token != null);
                    const payload = try self.analyser.resolveSwitchCaptureValue(
                        condition,
                        tree,
                        switch_node,
                        switch_case,
                        false,
                    ) orelse return null;
                    break :captured try self.captureTargetPointer(
                        capture_target orelse return null,
                        payload,
                        if (has_payload_field) .{ .field = active_field.? } else null,
                    ) orelse return null;
                } else try self.analyser.resolveSwitchCaptureValue(condition, tree, switch_node, switch_case, false) orelse return null;
                try self.bind(handle, name_token, captured);
                if (tree.tokenTag(name_token + 1) == .comma) {
                    const tag = try self.analyser.resolveSwitchCaptureValue(condition, tree, switch_node, switch_case, true) orelse return null;
                    try self.bind(handle, name_token + 2, tag);
                }
            }
            return target;
        }
        return null;
    }

    fn switchLoop(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        expression: bool,
        destination: ResultLocation,
        preserve_capture_target: bool,
    ) Error!Flow {
        const tree = &handle.tree;
        const switch_node = tree.switchFull(node);
        const label_token = switch_node.label_token orelse return .unknown;
        const continue_by_ref = switchHasPointerCapture(tree, switch_node);
        var reference = if (continue_by_ref)
            try self.referenceForNode(handle, switch_node.ast.condition) orelse return .unknown
        else
            null;
        var condition = if (reference) |target|
            try self.readReference(target) orelse return .unknown
        else
            try self.eval(handle, switch_node.ast.condition) orelse return .unknown;
        const condition_type = try condition.typeOf(self.analyser);
        const context: BreakContext = .{
            .parent = self.break_context,
            .label = label_token,
            .destination = destination,
            .is_loop = false,
            .preserve_capture_target = preserve_capture_target,
            .continue_destination = condition_type,
            .continue_by_ref = continue_by_ref,
        };
        self.break_context = &context;
        defer self.break_context = context.parent;
        self.loop_depth += 1;
        defer self.loop_depth -= 1;

        while (true) {
            const target = try self.switchTargetForCondition(
                handle,
                node,
                condition,
                if (reference) |value| .{ .reference = value } else null,
            ) orelse return .unknown;
            const flow: Flow = if (expression) expression_flow: {
                const result: ?EvaluatedSource = if (preserve_capture_target) capture: {
                    const operand = try self.captureOperand(handle, target, 0) orelse break :capture null;
                    const capture_target: ?*CaptureTarget = if (operand.target) |operand_target| stored: {
                        const stored = try self.analyser.arena.create(CaptureTarget);
                        stored.* = operand_target;
                        break :stored stored;
                    } else null;
                    break :capture .{ .value = operand.value, .source_node = target, .capture_target = capture_target };
                } else try self.evalSourceWithResultLocation(handle, target, destination);
                if (self.pending_flow) |pending| {
                    self.pending_flow = null;
                    break :expression_flow pending;
                }
                break :expression_flow if (result) |value| .{ .value = value } else .unknown;
            } else try self.statement(handle, target);
            switch (flow) {
                .continued => |continued| {
                    const target_label = continued.target orelse return flow;
                    if (!std.mem.eql(u8, tree.tokenSlice(label_token), tree.tokenSlice(target_label))) return flow;
                    const next = continued.result orelse return .unknown;
                    condition = next.value;
                    reference = next.reference;
                },
                .stopped => |stopped| {
                    const target_label = stopped.target orelse return flow;
                    if (!std.mem.eql(u8, tree.tokenSlice(label_token), tree.tokenSlice(target_label))) return flow;
                    if (stopped.result) |result| return if (expression) .{ .value = result } else .unknown;
                    return .next;
                },
                else => return flow,
            }
        }
    }

    fn internVectorOperand(self: *Interpreter, value: Type) Error!?Type {
        if (value.data != .comptime_value) return value;
        const type_index = value.data.comptime_value.ty.ipIndex() orelse return value;
        // Scalar operands repeat across fields of one aggregate. Remember the
        // last non-vector answer so the pool lookup only runs once.
        if (self.last_vector_operand_check) |last| {
            if (last.type_index == type_index and !last.is_vector) return value;
        }
        const vector = switch (self.analyser.ip.indexToKey(type_index)) {
            .vector_type => |vector| vector,
            else => {
                self.last_vector_operand_check = .{ .type_index = type_index, .is_vector = false };
                return value;
            },
        };
        const items = Value.elements(value) orelse return null;
        if (items.len != vector.len) return null;
        const indices = try self.analyser.arena.alloc(InternPool.Index, items.len);
        for (items, indices) |item, *index| {
            index.* = try self.analyser.coerceComptimeIPValue(vector.child, item) orelse return null;
        }
        const aggregate = try self.analyser.ip.get(.{ .aggregate = .{
            .ty = type_index,
            .values = try self.analyser.ip.getIndexSlice(indices),
        } });
        return Type.fromIP(self.analyser, type_index, aggregate);
    }

    fn compoundOperandType(self: *Interpreter, destination: Type, operation: Ast.Node.Tag) Error!?Type {
        if (operation == .shl_sat) return null;
        if (operation == .shl or operation == .shr) {
            const type_index = destination.ipIndex() orelse return null;
            if (type_index == .comptime_int_type) return destination;
            switch (self.analyser.ip.indexToKey(type_index)) {
                .vector_type => |vector| {
                    const child = try self.compoundOperandType(Type.fromIP(self.analyser, .type_type, vector.child), operation) orelse return null;
                    return self.analyser.resolveComptimeVectorType(vector.len, child);
                },
                else => {},
            }
            if (self.analyser.ip.zigTypeTag(type_index) != .int) return null;
            const bits = self.analyser.ip.intInfo(type_index, builtin.target).bits;
            const shift_type = try self.analyser.ip.get(.{ .int_type = .{
                .signedness = .unsigned,
                .bits = if (bits == 0) 0 else std.math.log2_int_ceil(u16, bits),
            } });
            return Type.fromIP(self.analyser, .type_type, shift_type);
        }
        // Consecutive writes target the same aggregate, so the operand type
        // for the same destination only needs to be computed once.
        if (destination.data == .ip_index) {
            const index = destination.data.ip_index.index orelse return destination;
            if (self.last_compound_operand) |last| {
                if (last.destination == index) return last.operand;
            }
            const operand = self.pointerCompoundOperandType(destination, operation);
            self.last_compound_operand = .{ .destination = index, .operand = operand };
            return operand;
        }
        return self.pointerCompoundOperandType(destination, operation);
    }

    fn pointerCompoundOperandType(self: *Interpreter, destination: Type, operation: Ast.Node.Tag) ?Type {
        const pointer_size = switch (destination.data) {
            .pointer => |pointer| pointer.size,
            .ip_index => |payload| switch (self.analyser.ip.indexToKey(payload.index orelse return destination)) {
                .pointer_type => |pointer| pointer.flags.size,
                else => null,
            },
            else => null,
        };
        if (pointer_size == .many or pointer_size == .c) {
            if (operation == .add or operation == .sub) return Type.fromIP(self.analyser, .type_type, .usize_type);
        }
        return destination;
    }

    fn storedResult(self: *Interpreter) EvaluatedSource {
        return .{
            .value = Type.fromIP(self.analyser, .void_type, .void_value),
            .source_node = null,
            .result_stored = true,
        };
    }

    fn storeDestructureComponent(self: *Interpreter, handle: *Handle, component: *DestructureComponent, result: EvaluatedSource) Error!bool {
        switch (component.*) {
            .discard => {},
            .declaration => |*decl| {
                decl.result = .{
                    .value = if (decl.ty) |ty|
                        try self.coerceAssignmentFromSource(handle, ty, result.value, result.source_node, null) orelse return false
                    else
                        result.value,
                    .source_node = null,
                };
            },
            .reference => |reference| return self.writeReference(handle, reference.target, result.value, result.source_node),
        }
        return true;
    }

    fn assignDestructure(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!Flow {
        const tree = &handle.tree;
        const assignment = tree.assignDestructure(node);
        if (assignment.ast.variables.len > self.budget.steps) return .unknown;
        const components = try self.analyser.arena.alloc(DestructureComponent, assignment.ast.variables.len);
        // Zig evaluates declaration alignments and types before any existing
        // lvalues, even when declarations and lvalues are interleaved.
        for (assignment.ast.variables, components) |lhs, *component| {
            component.* = .discard;
            const decl = tree.fullVarDecl(lhs) orelse continue;
            if (decl.ast.align_node.unwrap()) |alignment| {
                _ = try self.eval(handle, alignment) orelse return .unknown;
            }
            component.* = .{ .declaration = .{
                .decl = decl,
                .ty = if (decl.ast.type_node.unwrap()) |type_node|
                    try self.eval(handle, type_node) orelse return .unknown
                else
                    null,
            } };
        }
        // Resolve every target exactly once before the RHS can mutate it.
        for (assignment.ast.variables, components) |lhs, *component| {
            if (component.* == .declaration) continue;
            if (tree.nodeTag(lhs) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(lhs)), "_")) continue;
            const target = try self.referenceForNode(handle, lhs) orelse return .unknown;
            const current = try self.readReference(target) orelse return .unknown;
            component.* = .{ .reference = .{ .target = target, .ty = try current.typeOf(self.analyser) } };
        }
        _ = try self.evalSourceWithResultLocation(handle, assignment.ast.value_expr, .{ .destructure = components }) orelse return .unknown;
        // New names are visible only after the entire RHS has been evaluated.
        for (components) |component| {
            if (component != .declaration) continue;
            const decl = component.declaration;
            const result = decl.result orelse return .unknown;
            if (!try self.declare(handle, decl.decl, result.value, result.source_node, decl.ty)) return .unknown;
        }
        return .next;
    }

    fn statement(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!Flow {
        const flow = if (self.pending_flow == null) try self.statementInner(handle, node) else .unknown;
        if (self.pending_flow) |pending| {
            self.pending_flow = null;
            return pending;
        }
        return flow;
    }

    fn statementInner(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!Flow {
        if (!self.tick()) return .unknown;
        const analyser = self.analyser;
        const tree = &handle.tree;
        const tag = tree.nodeTag(node);
        switch (tag) {
            .block, .block_semicolon, .block_two, .block_two_semicolon => {
                return switch (try self.block(handle, node, .none, false)) {
                    .value => .next,
                    else => |flow| flow,
                };
            },
            .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {
                const decl = tree.fullVarDecl(node).?;
                const init_node = decl.ast.init_node.unwrap() orelse return .unknown;
                const declared_type = if (decl.ast.type_node.unwrap()) |type_node|
                    try self.eval(handle, type_node) orelse return .unknown
                else
                    null;
                const evaluated = try self.evalSourceWithType(handle, init_node, declared_type);
                const value = if (evaluated) |result| result.value else Type.unknown_type;
                const source_node = if (evaluated) |result| result.source_node else init_node;
                if (!try self.declare(handle, decl, value, source_node, declared_type)) return .unknown;
                return .next;
            },
            else => {},
        }
        switch (tag) {
            .@"comptime", .@"nosuspend" => return self.statement(handle, tree.nodeData(node).node),
            .@"try" => {
                _ = try self.eval(handle, node) orelse return .unknown;
                return .next;
            },
            .@"catch", .@"orelse" => {
                _ = try self.eval(handle, node) orelse return .unknown;
                return .next;
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const value = try self.eval(handle, node) orelse return .unknown;
                if (value.ipIndex() != .void_value) return .unknown;
                return .next;
            },
            .@"return" => return .{
                .returned = if (tree.nodeData(node).opt_node.unwrap()) |expression| blk: {
                    const result = (if (self.return_type) |destination|
                        try self.evalTypedSource(handle, expression, destination)
                    else
                        try self.evalSource(handle, expression)) orelse return .unknown;
                    break :blk .{
                        // Existing type values keep their nominal identity;
                        // source instances still retain the function's bindings.
                        .value = if (result.value.is_type_val) result.value else try self.captureBindings(result.value),
                        .source_node = result.source_node,
                    };
                } else .{
                    .value = Type.fromIP(analyser, .void_type, .void_value),
                    .source_node = null,
                },
            },
            .@"continue" => {
                const label, const operand = tree.nodeData(node).opt_token_and_opt_node;
                const target_label = label.unwrap();
                const result: ?ContinueResult = if (operand.unwrap()) |expression| blk: {
                    var context = self.break_context;
                    const target: *const BreakContext = while (context) |target| : (context = target.parent) {
                        const continue_label = target_label orelse continue;
                        const context_label = target.label orelse continue;
                        if (std.mem.eql(u8, tree.tokenSlice(continue_label), tree.tokenSlice(context_label)) and
                            target.continue_destination != null) break target;
                    } else return .unknown;
                    if (target.continue_by_ref) {
                        const reference = try self.referenceForNode(handle, expression) orelse return .unknown;
                        const value = try self.readReference(reference) orelse return .unknown;
                        _ = try self.coerce(target.continue_destination.?, value) orelse return .unknown;
                        break :blk .{
                            .value = value,
                            .reference = reference,
                        };
                    }
                    const evaluated = try self.evalTypedSource(handle, expression, target.continue_destination.?) orelse return .unknown;
                    const value = try self.coerceFromSource(
                        handle,
                        target.continue_destination.?,
                        evaluated.value,
                        evaluated.source_node,
                        null,
                        self.optionalPayloadType(target.continue_destination.?) != null,
                    ) orelse return .unknown;
                    break :blk .{ .value = value };
                } else null;
                return .{ .continued = .{ .target = target_label, .result = result } };
            },
            .@"break" => {
                const label, const operand = tree.nodeData(node).opt_token_and_opt_node;
                const result: ?EvaluatedSource = if (operand.unwrap()) |expression| blk: {
                    var context = self.break_context;
                    const break_target: ?*const BreakContext = while (context) |target| : (context = target.parent) {
                        if (label.unwrap()) |target_label| {
                            const context_label = target.label orelse continue;
                            if (!std.mem.eql(u8, tree.tokenSlice(target_label), tree.tokenSlice(context_label))) continue;
                        } else if (!target.is_loop) continue;
                        break target;
                    } else null;
                    const destination: ResultLocation = if (break_target) |target| target.destination else .none;
                    if (break_target) |target| {
                        if (target.preserve_capture_target) {
                            const captured = try self.captureOperand(handle, expression, 0) orelse return .unknown;
                            const capture_target: ?*CaptureTarget = if (captured.target) |captured_target| stored: {
                                const stored = try self.analyser.arena.create(CaptureTarget);
                                stored.* = captured_target;
                                break :stored stored;
                            } else null;
                            break :blk .{
                                .value = if (captured.value.is_type_val) captured.value else try self.captureBindings(captured.value),
                                .source_node = expression,
                                .capture_target = capture_target,
                            };
                        }
                    }
                    const evaluated = try self.evalSourceWithResultLocation(handle, expression, destination) orelse return .unknown;
                    break :blk .{
                        .value = if (evaluated.value.is_type_val) evaluated.value else try self.captureBindings(evaluated.value),
                        .source_node = evaluated.source_node,
                        .result_stored = evaluated.result_stored,
                    };
                } else null;
                return .{ .stopped = .{ .target = label.unwrap(), .result = result } };
            },
            .if_simple, .@"if" => {
                const target = try self.ifTarget(handle, node) orelse return .unknown;
                return switch (target) {
                    .none => .next,
                    .node => |target_node| self.statement(handle, target_node),
                };
            },
            .for_simple, .@"for" => return self.forLoop(handle, tree.fullFor(node).?, false, .none, false),
            .while_simple, .while_cont, .@"while" => return self.whileLoop(handle, ast.fullWhile(tree, node).?, false, .none, false),
            .@"switch", .switch_comma => {
                if (tree.switchFull(node).label_token != null) return self.switchLoop(handle, node, false, .none, false);
                const target = try self.switchTarget(handle, node) orelse return .unknown;
                return self.statement(handle, target);
            },
            .assign => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                if (tree.nodeTag(lhs) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(lhs)), "_")) {
                    _ = try self.eval(handle, rhs);
                    return .next;
                }
                const target = try self.referenceForNode(handle, lhs) orelse return .unknown;
                const current = try self.readReference(target) orelse return .unknown;
                const destination = try current.typeOf(analyser);
                _ = try self.evalSourceWithResultLocation(handle, rhs, .{ .reference = .{
                    .target = target,
                    .ty = destination,
                } }) orelse return .unknown;
                return .next;
            },
            .assign_destructure => return self.assignDestructure(handle, node),
            .assign_mul,
            .assign_div,
            .assign_mod,
            .assign_add,
            .assign_sub,
            .assign_shl,
            .assign_shl_sat,
            .assign_shr,
            .assign_bit_and,
            .assign_bit_xor,
            .assign_bit_or,
            .assign_mul_wrap,
            .assign_add_wrap,
            .assign_sub_wrap,
            .assign_mul_sat,
            .assign_add_sat,
            .assign_sub_sat,
            => |assignment_tag| {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                const operation_tag: Ast.Node.Tag = switch (assignment_tag) {
                    .assign_mul => .mul,
                    .assign_div => .div,
                    .assign_mod => .mod,
                    .assign_add => .add,
                    .assign_sub => .sub,
                    .assign_shl => .shl,
                    .assign_shl_sat => .shl_sat,
                    .assign_shr => .shr,
                    .assign_bit_and => .bit_and,
                    .assign_bit_xor => .bit_xor,
                    .assign_bit_or => .bit_or,
                    .assign_mul_wrap => .mul_wrap,
                    .assign_add_wrap => .add_wrap,
                    .assign_sub_wrap => .sub_wrap,
                    .assign_mul_sat => .mul_sat,
                    .assign_add_sat => .add_sat,
                    .assign_sub_sat => .sub_sat,
                    else => unreachable,
                };
                var storage: *Value.Cell = undefined;
                var target: ?*Value.Reference = null;
                var lhs_value: Type = undefined;
                var field_name: ?[]const u8 = null;
                var field_position: ?usize = null;
                if (try self.localFieldReferenceParts(handle, lhs)) |pair| {
                    if (pair.position) |position| {
                        // Match readReference: detach the snapshot path before
                        // the value can escape into the binary operation.
                        pair.storage.freezeFieldPath(position);
                        storage = pair.storage;
                        lhs_value = pair.value;
                        field_name = pair.name;
                        field_position = pair.position;
                    } else {
                        const reference = try self.referenceForNode(handle, lhs) orelse return .unknown;
                        reference.storage.freezePath(reference.path);
                        storage = reference.storage;
                        target = reference;
                        lhs_value = pair.value;
                    }
                } else {
                    const reference = try self.referenceForNode(handle, lhs) orelse return .unknown;
                    storage = reference.storage;
                    target = reference;
                    lhs_value = try self.readReference(reference) orelse return .unknown;
                }
                const destination = try lhs_value.typeOf(analyser);
                const operand_type = try self.compoundOperandType(destination, operation_tag);
                const rhs_value = if (operand_type) |ty| blk: {
                    if (try self.literalValueWithType(handle, rhs, ty)) |literal| break :blk literal;
                    const evaluated = try self.evalSourceWithType(handle, rhs, operand_type) orelse return .unknown;
                    break :blk try self.coerceFromSource(handle, ty, evaluated.value, evaluated.source_node, null, false) orelse return .unknown;
                } else blk: {
                    const evaluated = try self.evalSourceWithType(handle, rhs, operand_type) orelse return .unknown;
                    break :blk evaluated.value;
                };
                const value: Type = blk: {
                    // Consecutive statements apply the same operation to the
                    // same interned operands, so the previous answer usually
                    // applies before any operand interning or dispatch.
                    const lhs_index = lhs_value.ipIndex();
                    const rhs_index = rhs_value.ipIndex();
                    if (lhs_index != null and rhs_index != null) {
                        if (self.last_compound_result) |last| {
                            if (last.tag == operation_tag and last.lhs == lhs_index.? and last.rhs == rhs_index.?)
                                break :blk last.result;
                        }
                    }
                    const result = try analyser.resolveComptimeBinaryValue(
                        operation_tag,
                        try self.internVectorOperand(lhs_value) orelse return .unknown,
                        try self.internVectorOperand(rhs_value) orelse return .unknown,
                        .{},
                    ) orelse return .unknown;
                    if (lhs_index != null and rhs_index != null) {
                        self.last_compound_result = .{
                            .tag = operation_tag,
                            .lhs = lhs_index.?,
                            .rhs = rhs_index.?,
                            .result = result,
                        };
                    }
                    break :blk result;
                };
                if (field_position) |position| {
                    if (!try self.writeReferenceAtField(handle, target, storage, lhs, field_name.?, position, value)) return .unknown;
                } else if (!try self.writeReferenceAlreadyTyped(handle, target.?, value, null)) return .unknown;
                return .next;
            },
            .call, .call_comma, .call_one, .call_one_comma => return self.call(handle, node),
            else => return .unknown,
        }
    }

    fn targetsLoop(tree: *const Ast, label_token: ?Ast.TokenIndex, target: ?Ast.TokenIndex) bool {
        const target_token = target orelse return true;
        const loop_label_token = label_token orelse return false;
        return std.mem.eql(u8, tree.tokenSlice(loop_label_token), tree.tokenSlice(target_token));
    }

    fn forLoop(
        self: *Interpreter,
        handle: *Handle,
        loop_node: Ast.full.For,
        expression: bool,
        destination: ResultLocation,
        preserve_capture_target: bool,
    ) Error!Flow {
        const analyser = self.analyser;
        const tree = &handle.tree;
        const context: BreakContext = .{
            .parent = self.break_context,
            .label = loop_node.label_token,
            .destination = destination,
            .is_loop = true,
            .preserve_capture_target = preserve_capture_target,
        };
        self.break_context = &context;
        defer self.break_context = context.parent;
        self.loop_depth += 1;
        defer self.loop_depth -= 1;
        const Input = union(enum) {
            sequence: struct {
                value: Type,
                reference: ?*Value.Reference,
            },
            range: usize,
        };
        const inputs = try analyser.arena.alloc(Input, loop_node.ast.inputs.len);
        var len: ?usize = null;
        for (loop_node.ast.inputs, inputs) |input, *resolved| {
            var count: ?usize = null;
            if (tree.nodeTag(input) == .for_range) {
                const start_node, const end_node = tree.nodeData(input).node_and_opt_node;
                const start = try self.integer(handle, start_node) orelse return .unknown;
                resolved.* = .{ .range = start };
                if (end_node.unwrap()) |end| {
                    const end_value = try self.integer(handle, end) orelse return .unknown;
                    count = std.math.sub(usize, end_value, start) catch return .unknown;
                }
            } else {
                const evaluated = try self.eval(handle, input) orelse return .unknown;
                const reference = if (evaluated.data == .comptime_value and evaluated.data.comptime_value.data == .reference)
                    evaluated.data.comptime_value.data.reference
                else
                    null;
                const sequence = if (reference) |target| try self.readReference(target) orelse return .unknown else evaluated;
                resolved.* = .{ .sequence = .{ .value = sequence, .reference = reference } };
                if (try Value.sequenceAlloc(analyser, sequence)) |view| {
                    count = view.len;
                } else {
                    const length = try analyser.resolveFieldAccess(sequence, "len") orelse return .unknown;
                    count = analyser.ip.toInt(length.ipIndex() orelse return .unknown, usize) orelse return .unknown;
                }
            }
            if (count) |n| {
                if (len != null and len.? != n) return .unknown;
                len = n;
            }
        }
        const count = len orelse return .unknown;
        if (count > self.budget.steps) return .unknown;
        for (0..count) |index| {
            var token = loop_node.payload_token;
            for (inputs) |input| {
                const capture_by_ref = tree.tokenTag(token) == .asterisk;
                const name_token = token + @intFromBool(capture_by_ref);
                const value = switch (input) {
                    .sequence => |sequence| if (capture_by_ref) blk: {
                        if (sequence.reference) |reference| {
                            const element = try self.extendReference(reference, .{ .index = index });
                            break :blk try self.referenceValue(element) orelse return .unknown;
                        }
                        break :blk try self.sequenceElementPointer(sequence.value, index) orelse return .unknown;
                    } else try analyser.resolveBracketAccessType(sequence.value, .{ .single = index }) orelse return .unknown,
                    .range => |start| if (capture_by_ref) return .unknown else Type.fromIP(analyser, .comptime_int_type, try analyser.ip.get(.{ .int_u64_value = .{
                        .ty = .comptime_int_type,
                        .int = std.math.add(usize, start, index) catch return .unknown,
                    } })),
                };
                try self.bind(handle, name_token, value);
                token = name_token + 2;
            }
            const flow = try self.statement(handle, loop_node.ast.then_expr);
            switch (flow) {
                .next => {},
                .continued => |continued| if (!targetsLoop(tree, loop_node.label_token, continued.target) or continued.result != null) return flow,
                .stopped => |stopped| {
                    if (!targetsLoop(tree, loop_node.label_token, stopped.target)) return flow;
                    if (stopped.result) |result| return if (expression) .{ .value = result } else .unknown;
                    return .next;
                },
                .value, .returned, .unknown => return flow,
            }
        }
        if (loop_node.ast.else_expr.unwrap()) |else_node| {
            if (expression) return .{ .value = try self.evalSourceWithResultLocation(handle, else_node, destination) orelse return .unknown };
            return self.statement(handle, else_node);
        }
        return .next;
    }

    fn whileLoop(
        self: *Interpreter,
        handle: *Handle,
        loop_node: Ast.full.While,
        expression: bool,
        destination: ResultLocation,
        preserve_capture_target: bool,
    ) Error!Flow {
        const context: BreakContext = .{
            .parent = self.break_context,
            .label = loop_node.label_token,
            .destination = destination,
            .is_loop = true,
            .preserve_capture_target = preserve_capture_target,
        };
        self.break_context = &context;
        defer self.break_context = context.parent;
        self.loop_depth += 1;
        defer self.loop_depth -= 1;
        while (true) {
            const condition = try self.conditionValue(handle, loop_node.ast.cond_expr, loop_node.payload_token, loop_node.error_token) orelse return .unknown;
            if (!condition) {
                if (loop_node.ast.else_expr.unwrap()) |else_node| {
                    if (expression) return .{ .value = try self.evalSourceWithResultLocation(handle, else_node, destination) orelse return .unknown };
                    return self.statement(handle, else_node);
                }
                return .next;
            }
            const flow = try self.statement(handle, loop_node.ast.then_expr);
            switch (flow) {
                .next => {},
                .continued => |continued| if (!targetsLoop(&handle.tree, loop_node.label_token, continued.target) or continued.result != null) return flow,
                .stopped => |stopped| {
                    if (!targetsLoop(&handle.tree, loop_node.label_token, stopped.target)) return flow;
                    if (stopped.result) |result| return if (expression) .{ .value = result } else .unknown;
                    return .next;
                },
                .value => return .unknown,
                .returned => |result| return .{ .returned = result },
                .unknown => return .unknown,
            }
            if (loop_node.ast.cont_expr.unwrap()) |cont_expr| {
                const cont_flow = try self.statement(handle, cont_expr);
                if (cont_flow != .next) return cont_flow;
            }
        }
    }

    const NodeReceiver = struct {
        node: Ast.Node.Index,
        value: Type,
        target: ?CaptureTarget = null,
    };

    const CallArguments = union(enum) {
        nodes: struct {
            explicit: []const Ast.Node.Index,
            receiver: ?NodeReceiver = null,
        },
        values: []const Type,

        fn len(arguments: CallArguments) usize {
            return switch (arguments) {
                .nodes => |nodes| nodes.explicit.len + @intFromBool(nodes.receiver != null),
                .values => |values| values.len,
            };
        }
    };

    fn callModifier(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
    ) Error!?std.builtin.CallModifier {
        const modifier = try self.analyser.instanceStdBuiltinType("CallModifier") orelse return null;
        const modifier_type = try modifier.typeOf(self.analyser);
        const value = try self.evaluateTypedExpression(handle, node, modifier_type) orelse return null;
        if (value.data != .enum_value) return null;
        return std.meta.stringToEnum(std.builtin.CallModifier, value.data.enum_value.tag);
    }

    fn atomicOrder(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
    ) Error!?std.builtin.AtomicOrder {
        const order_instance = try self.analyser.instanceStdBuiltinType("AtomicOrder") orelse return null;
        const order_type = try order_instance.typeOf(self.analyser);
        const value = try self.evaluateTypedExpression(handle, node, order_type) orelse return null;
        if (value.data != .enum_value) return null;
        return std.meta.stringToEnum(std.builtin.AtomicOrder, value.data.enum_value.tag);
    }

    fn atomicRmwOperation(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
    ) Error!?std.builtin.AtomicRmwOp {
        const operation_instance = try self.analyser.instanceStdBuiltinType("AtomicRmwOp") orelse return null;
        const operation_type = try operation_instance.typeOf(self.analyser);
        const value = try self.evaluateTypedExpression(handle, node, operation_type) orelse return null;
        if (value.data != .enum_value) return null;
        return std.meta.stringToEnum(std.builtin.AtomicRmwOp, value.data.enum_value.tag);
    }

    fn supportsAtomicValue(
        self: *Interpreter,
        ty: Type,
        allow_float: bool,
        allow_packed_struct: bool,
    ) Error!bool {
        if (!ty.is_type_val) return false;
        const max_bits = maxAtomicBits();
        if (allow_packed_struct and ty.isAtomicPackedStructType(self.analyser)) {
            const bits = try self.analyser.resolveComptimeTypeSizeValue(ty, .bit_size) orelse return false;
            return (self.analyser.ip.toInt(bits.ipIndex() orelse return false, u16) orelse return false) <=
                max_bits;
        }
        if (ty.isAtomicSinglePointerValueType(self.analyser)) return true;
        if (ty.isEnumType(self.analyser)) {
            const bits = try self.analyser.resolveComptimeTypeSizeValue(ty, .bit_size) orelse return false;
            return (self.analyser.ip.toInt(bits.ipIndex() orelse return false, u16) orelse return false) <=
                max_bits;
        }
        return switch (ty.data) {
            .pointer => |pointer| pointer.size == .one,
            .ip_index => |payload| switch (self.analyser.ip.zigTypeTag(payload.index orelse return false) orelse return false) {
                .bool => true,
                .int => self.analyser.ip.intInfo(payload.index.?, builtin.target).bits <= max_bits,
                .float => allow_float and
                    self.analyser.ip.floatBits(payload.index.?, builtin.target) <= max_bits,
                .pointer => self.analyser.ip.indexToKey(payload.index.?).pointer_type.flags.size == .one,
                else => false,
            },
            else => false,
        };
    }

    fn maxAtomicBits() u16 {
        return switch (builtin.target.cpu.arch) {
            .aarch64, .aarch64_be => 128,
            .mips64, .mips64el => 64,
            .x86_64 => if (builtin.target.cpu.has(.x86, .cx16)) 128 else 64,
            else => builtin.target.ptrBitWidth(),
        };
    }

    fn supportsAtomicReference(
        self: *Interpreter,
        reference: *Value.Reference,
        element_type: Type,
    ) Error!bool {
        return self.supportsAtomicPath(
            try reference.storage.value.typeOf(self.analyser),
            reference.path,
            element_type,
        );
    }

    fn supportsAtomicPointee(
        self: *Interpreter,
        pointee: Value.Pointee,
        element_type: Type,
    ) Error!bool {
        for (pointee.path) |access| switch (access) {
            .index => {},
            else => return false,
        };
        if (pointee.temporary_value == null) {
            if (!pointee.is_static and pointee.root_value == null) return false;
            const declaration: Analyser.DeclWithHandle = .{
                .decl = .{ .ast_node = pointee.source.node },
                .handle = pointee.source.handle,
                .container_type = pointee.container_type,
            };
            if (!declaration.isConst()) return false;
        }
        return (try pointee.value.typeOf(self.analyser)).eql(element_type);
    }

    fn supportsAtomicPath(
        self: *Interpreter,
        root_type: Type,
        path: []const Value.Reference.Access,
        element_type: Type,
    ) bool {
        var current_type = root_type;
        for (path) |access| {
            const index = switch (access) {
                .index => |index| index,
                else => return false,
            };
            const info = self.fixedArrayInfo(current_type) orelse return false;
            if (index >= info.len) return false;
            current_type = info.element_type;
        }
        return current_type.eql(element_type);
    }

    fn atomicRmwValue(
        self: *Interpreter,
        element_type: Type,
        operation: std.builtin.AtomicRmwOp,
        current: Type,
        operand: Type,
    ) Error!?Type {
        if (operation == .Xchg) return operand;
        const type_index = element_type.ipIndex() orelse return null;
        const type_tag = self.analyser.ip.zigTypeTag(type_index) orelse return null;
        return switch (operation) {
            .Xchg => unreachable,
            .Add => self.analyser.resolveComptimeBinaryValue(
                if (type_tag == .int) .add_wrap else .add,
                current,
                operand,
                .{},
            ),
            .Sub => self.analyser.resolveComptimeBinaryValue(
                if (type_tag == .int) .sub_wrap else .sub,
                current,
                operand,
                .{},
            ),
            .And => if (type_tag == .int)
                self.analyser.resolveComptimeBinaryValue(.bit_and, current, operand, .{})
            else
                null,
            .Or => if (type_tag == .int)
                self.analyser.resolveComptimeBinaryValue(.bit_or, current, operand, .{})
            else
                null,
            .Xor => if (type_tag == .int)
                self.analyser.resolveComptimeBinaryValue(.bit_xor, current, operand, .{})
            else
                null,
            .Nand => nand: {
                if (type_tag != .int) return null;
                const value = try self.analyser.resolveComptimeBinaryValue(.bit_and, current, operand, .{}) orelse
                    return null;
                break :nand self.analyser.resolveComptimeUnaryValue(.bit_not, value);
            },
            .Min, .Max => {
                const operands = [_]Type{ current, operand };
                return self.analyser.resolveComptimeMinMaxValue(
                    &operands,
                    if (operation == .Min) .min else .max,
                );
            },
        };
    }

    fn callArgumentValues(
        self: *Interpreter,
        handle: *Handle,
        node: Ast.Node.Index,
        value: Type,
    ) Error!?[]const Type {
        var buffer: [2]Ast.Node.Index = undefined;
        if (handle.tree.fullStructInit(&buffer, unwrapGroupedSource(&handle.tree, node))) |literal| {
            if (literal.ast.type_expr == .none and literal.ast.fields.len == 0) return &.{};
        }
        if (value.ipIndex() == .empty_aggregate) return &.{};
        if (!(try value.typeOf(self.analyser)).isTupleType(self.analyser)) return null;
        return self.mutableElements(value);
    }

    fn invoke(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!Flow {
        var buffer: [1]Ast.Node.Index = undefined;
        const call_node = handle.tree.fullCall(&buffer, node).?;
        const target = target: {
            const previous_receiver = self.pending_call_receiver;
            const previous_capture = self.capture_call_receiver;
            self.pending_call_receiver = null;
            self.capture_call_receiver = true;
            defer {
                self.capture_call_receiver = previous_capture;
                self.pending_call_receiver = previous_receiver;
            }
            const callable = try self.eval(handle, call_node.ast.fn_expr) orelse return .unknown;
            var receiver = if (callable.isFunc() and
                // Within an interpreted function, void methods may update
                // storage used by later expressions. At an analysis entry
                // point, only value-returning methods need evaluation.
                ((try callable.data.function.return_value.typeOf(self.analyser)).ipIndex() != .void_type or
                    self.interpreting_function) and
                if (self.pending_call_receiver) |captured|
                    try self.isCapturedInstanceCall(handle, call_node, callable, captured.value)
                else
                    false)
                self.pending_call_receiver
            else
                null;
            if (receiver) |*value| {
                if (!Value.isKnown(value.value, self.analyser, 0) and
                    handle.tree.nodeTag(value.node) == .identifier)
                {
                    value.value = try self.staticCaptureValue(handle, value.node) orelse value.value;
                }
            }
            break :target .{ .callable = callable, .receiver = receiver };
        };
        var callable = target.callable;
        const receiver = target.receiver;
        if (receiver) |value| {
            const receiver_type = try value.value.typeOf(self.analyser);
            if (receiver_type.data == .container) {
                const container_type = try self.analyser.arena.create(Type);
                container_type.* = receiver_type;
                callable.data.function.container_type = container_type;
            }
            const parameters = callable.data.function.parameters;
            if (parameters.len != call_node.ast.params.len + 1) return .unknown;
            // A known receiver supports comptime expressions even when a
            // type function's return is analyzed without running its body.
            // Evaluate arguments once and in order in invokeFunction. Keep
            // unknown runtime receivers on the existing inference path.
            if (!self.interpreting_function and !Value.isKnown(value.value, self.analyser, 0)) {
                for (parameters[1..], call_node.ast.params) |parameter, argument| {
                    if (parameter.modifier != .comptime_param and
                        !isLiteralInitializer(&handle.tree, argument, 0))
                    {
                        return .unknown;
                    }
                }
            }
        }
        return self.invokeFunction(handle, callable, .{ .nodes = .{
            .explicit = call_node.ast.params,
            .receiver = receiver,
        } });
    }

    fn isCapturedInstanceCall(self: *Interpreter, handle: *Handle, call_node: Ast.full.Call, callable: Type, receiver: Type) Error!bool {
        if (receiver.is_type_val or handle.tree.nodeTag(call_node.ast.fn_expr) != .field_access) return false;
        const analyser = self.analyser;
        const runtime_receiver = try (try receiver.typeOf(analyser)).instanceUnchecked(analyser);
        const member_container = try analyser.resolveDerefType(runtime_receiver) orelse runtime_receiver;
        const field_token = handle.tree.nodeData(call_node.ast.fn_expr).node_and_token[1];
        const field_name = try analyser.identifierTokenName(&handle.tree, field_token) orelse return false;
        if (try analyser.lookupSymbolContainer(member_container, field_name, .field)) |member| {
            return analyser.isInstanceMemberAccess(runtime_receiver, member, callable);
        }
        return analyser.firstParamIs(callable, try runtime_receiver.typeOf(analyser));
    }

    fn invokeFunction(
        self: *Interpreter,
        handle: *Handle,
        callable: Type,
        arguments: CallArguments,
    ) Error!Flow {
        const analyser = self.analyser;
        const function = try analyser.resolveFuncProtoOfCallable(callable) orelse return .unknown;
        const info = function.data.function;
        // A function value coerced to an anonymous function-pointer type keeps
        // only the proto node, so a call through that pointer cannot run the
        // declaration body and resolves to unknown.
        if (info.parameters.len != arguments.len() or info.handle.tree.nodeTag(info.fn_node) != .fn_decl) return .unknown;
        const is_mem_eql = info.parameters.len == 3 and
            if (info.name) |name| std.mem.eql(u8, name, "eql") and
                std.mem.endsWith(u8, info.handle.uri.raw, "/std/mem.zig") else false;
        const is_meta_eql = info.parameters.len == 2 and
            if (info.name) |name| std.mem.eql(u8, name, "eql") and
                std.mem.endsWith(u8, info.handle.uri.raw, "/std/meta.zig") else false;
        const is_field_enum = info.parameters.len == 1 and
            if (info.name) |name| std.mem.eql(u8, name, "FieldEnum") and
                std.mem.endsWith(u8, info.handle.uri.raw, "/std/meta.zig") else false;
        const is_args_tuple = info.parameters.len == 1 and
            if (info.name) |name| std.mem.eql(u8, name, "ArgsTuple") and
                std.mem.endsWith(u8, info.handle.uri.raw, "/std/meta.zig") else false;
        var reflected_type_argument: ?Type = null;
        var mem_eql_arguments: [3]Type = undefined;
        var meta_eql_arguments: [2]Type = undefined;
        var fn_buffer: [1]Ast.Node.Index = undefined;
        const fn_proto = info.handle.tree.fullFnProto(&fn_buffer, info.fn_node).?;
        var child: Interpreter = .{
            .analyser = analyser,
            .bindings = if (info.container_type.data == .container)
                try info.container_type.data.container.bound_params.clone(analyser.arena)
            else
                .empty,
            .container_type = if (info.container_type.data == .container and
                info.container_type.data.container.scope_handle.scope != .root)
                info.container_type.*
            else
                null,
            .budget = self.budget,
        };
        if (info.container_type.data == .container) {
            const display_params = &info.container_type.data.container.display_params;
            for (display_params.keys(), display_params.values()) |token_handle, node_handle| {
                const value = try analyser.resolveComptimeDisplayArgument(token_handle, node_handle) orelse continue;
                try child.bindings.put(analyser.arena, token_handle, value);
            }
        }
        var parameter_iterator: ast.FnParamIterator = .init(&fn_proto, &info.handle.tree);
        for (info.parameters, 0..) |parameter, index| {
            const source_parameter = parameter_iterator.next();
            var parameter_type = try analyser.resolveGenericType(parameter.type, child.bindings);
            if (analyser.hasUnresolvedType(parameter_type) or
                try analyser.functionParameterTypeNeedsEvaluation(info, index))
            resolve_parameter: {
                const type_node = (source_parameter orelse break :resolve_parameter).type_expr orelse
                    break :resolve_parameter;
                const old_interpreter = analyser.comptime_interpreter;
                const old_bindings = analyser.generic_bindings;
                const old_bindings_mutable = analyser.specialization_bindings_mutable;
                analyser.comptime_interpreter = &child;
                analyser.generic_bindings = &child.bindings;
                analyser.specialization_bindings_mutable = true;
                defer {
                    analyser.comptime_interpreter = old_interpreter;
                    analyser.generic_bindings = old_bindings;
                    analyser.specialization_bindings_mutable = old_bindings_mutable;
                }
                const resolved = try child.eval(info.handle, type_node) orelse
                    break :resolve_parameter;
                if (resolved.is_type_val) parameter_type = resolved;
            }
            const value = switch (arguments) {
                .nodes => |nodes| value: {
                    const is_receiver = nodes.receiver != null and index == 0;
                    const argument_node = if (is_receiver)
                        nodes.receiver.?.node
                    else
                        nodes.explicit[index - @intFromBool(nodes.receiver != null)];
                    const captured = if (is_receiver)
                        nodes.receiver.?.value
                    else
                        null;
                    if (parameter.type.data == .anytype_parameter or !parameter_type.is_type_val) {
                        break :value captured orelse try self.eval(handle, argument_node) orelse return .unknown;
                    }
                    const evaluated = if (captured) |_|
                        EvaluatedSource{
                            .value = try self.methodReceiverValue(handle, nodes.receiver.?, parameter_type) orelse return .unknown,
                            .source_node = null,
                        }
                    else
                        try self.evalTypedSource(handle, argument_node, parameter_type) orelse return .unknown;
                    break :value try self.coerceFromSource(
                        handle,
                        parameter_type,
                        evaluated.value,
                        evaluated.source_node,
                        null,
                        self.optionalPayloadType(parameter_type) != null,
                    ) orelse return .unknown;
                },
                .values => |values| if (parameter.type.data == .anytype_parameter or !parameter_type.is_type_val)
                    values[index]
                else
                    try self.coerceFromSource(
                        handle,
                        parameter_type,
                        values[index],
                        null,
                        null,
                        self.optionalPayloadType(parameter_type) != null,
                    ) orelse return .unknown,
            };
            if (is_mem_eql) mem_eql_arguments[index] = value;
            if (is_meta_eql) meta_eql_arguments[index] = value;
            if (is_field_enum or is_args_tuple) reflected_type_argument = value;
            try child.bind(info.handle, parameter.name_token orelse return .unknown, value);
            if (parameter.type.data == .anytype_parameter) {
                try child.bindings.put(analyser.arena, parameter.type.data.anytype_parameter.token_handle, try value.typeOf(analyser));
            }
        }
        if (reflected_type_argument) |container_type| {
            const reflected_type = if (is_args_tuple)
                try analyser.resolveArgsTupleType(container_type)
            else
                try analyser.resolveFieldEnumType(container_type);
            if (reflected_type) |ty| {
                return .{ .returned = .{ .value = ty, .source_node = null } };
            }
        }
        if (is_mem_eql and
            mem_eql_arguments[0].ipIndex() == .u8_type and
            mem_eql_arguments[1].data == .string_value and
            mem_eql_arguments[2].data == .string_value)
        {
            const equal = std.mem.eql(
                u8,
                mem_eql_arguments[1].data.string_value.bytes,
                mem_eql_arguments[2].data.string_value.bytes,
            );
            return .{ .returned = .{
                .value = Type.fromIP(analyser, .bool_type, if (equal) .bool_true else .bool_false),
                .source_node = null,
            } };
        }
        if (is_meta_eql and meta_eql_arguments[0].data == .enum_value) {
            const lhs = meta_eql_arguments[0].data.enum_value;
            const lhs_payload = try analyser.resolveFieldAccess(meta_eql_arguments[0], lhs.tag) orelse
                Type.unknown_type;
            if (lhs_payload.ipIndex() == .void_value) {
                const rhs_tag = if (meta_eql_arguments[1].data == .enum_value)
                    meta_eql_arguments[1].data.enum_value.tag
                else rhs_tag: {
                    const nodes = switch (arguments) {
                        .nodes => |nodes| nodes,
                        .values => break :rhs_tag null,
                    };
                    const rhs_node = nodes.explicit[1 - @intFromBool(nodes.receiver != null)];
                    if (handle.tree.nodeTag(rhs_node) != .enum_literal) break :rhs_tag null;
                    break :rhs_tag try analyser.identifierTokenName(&handle.tree, handle.tree.nodeMainToken(rhs_node));
                };
                if (rhs_tag) |tag| {
                    const rhs_field = try analyser.lookupSymbolContainer(lhs.enum_type.*, tag, .field);
                    if (rhs_field) |field| {
                        const rhs_type = try field.resolveType(analyser) orelse Type.unknown_type;
                        if ((try rhs_type.typeOf(analyser)).ipIndex() == .void_type) {
                            const equal = std.mem.eql(u8, lhs.tag, tag);
                            return .{ .returned = .{
                                .value = Type.fromIP(analyser, .bool_type, if (equal) .bool_true else .bool_false),
                                .source_node = null,
                            } };
                        }
                    }
                }
            }
        }
        const is_type_function = Analyser.isTypeFunction(&info.handle.tree, fn_proto);
        // Argument expressions and parameter type expressions have already
        // run. Reuse only completed type results whose inputs cannot observe
        // mutable storage; effectful pointer arguments must execute each call.
        const type_call_key: ?SpecializationKey = if (is_type_function and
            for (child.bindings.values()) |value| {
                if (!isCacheableTypeCallValue(analyser, value, 0)) break false;
            } else true)
            .init(.{ .node = info.fn_node, .uri = info.handle.uri }, info.container_type.*, try child.bindings.clone(analyser.arena), if (analyser.display_bindings) |bindings| try bindings.clone(analyser.arena) else .empty)
        else
            null;
        if (type_call_key) |key| {
            if (analyser.comptime_type_call_results.get(key)) |cached|
                return .{ .returned = .{ .value = cached, .source_node = null } };
        }
        const return_type = if (is_type_function)
            Type.fromIP(analyser, .type_type, .type_type)
        else return_type: {
            var return_value = try analyser.resolveGenericType(info.return_value.*, child.bindings);
            const return_type_node = fn_proto.ast.return_type.unwrap();
            const has_nested_container_return = return_value.data == .container and
                if (return_type_node) |return_node| switch (info.handle.tree.nodeTag(unwrapGroupedSource(
                    &info.handle.tree,
                    return_node,
                ))) {
                    .call, .call_comma, .call_one, .call_one_comma => true,
                    else => false,
                } else false;
            // A source return expression may depend on bound values even
            // when its current representation appears concrete, or hides an
            // unresolved array length beneath a pointer/optional/aggregate.
            if (has_nested_container_return or analyser.hasUnresolvedType(return_value) or
                try analyser.functionReturnTypeDependsOnParameters(info))
            {
                const old_interpreter = analyser.comptime_interpreter;
                const old_bindings = analyser.generic_bindings;
                analyser.comptime_interpreter = &child;
                analyser.generic_bindings = &child.bindings;
                defer {
                    analyser.comptime_interpreter = old_interpreter;
                    analyser.generic_bindings = old_bindings;
                }
                if (return_type_node) |return_node| {
                    const specialized_type = try child.eval(info.handle, return_node) orelse return .unknown;
                    if (!specialized_type.is_type_val) return .unknown;
                    return_value = if (ast.hasInferredError(&info.handle.tree, fn_proto))
                        try (try Type.createErrorUnionType(analyser, null, specialized_type)).instanceUnchecked(analyser)
                    else
                        try specialized_type.instanceUnchecked(analyser);
                }
            }
            break :return_type try return_value.typeOf(analyser);
        };
        child.return_type = return_type;
        const quota_effects_before_body = self.budget.quota_effects;
        var flow = try child.run(info.handle, info.handle.tree.nodeData(info.fn_node).node_and_node[1]);
        const body_completed = flow == .returned or flow == .next;
        if (flow == .unknown and is_type_function) {
            const fallback = resolve: {
                const old_interpreter = analyser.comptime_interpreter;
                const old_bindings = analyser.generic_bindings;
                analyser.comptime_interpreter = &child;
                analyser.generic_bindings = &child.bindings;
                defer {
                    analyser.comptime_interpreter = old_interpreter;
                    analyser.generic_bindings = old_bindings;
                }
                break :resolve try analyser.resolveTrailingTypeFunctionReturn(info.handle, info.fn_node);
            };
            if (fallback) |value| {
                flow = .{ .returned = .{
                    .value = try child.captureBindings(value),
                    .source_node = null,
                } };
            }
        }
        const old_interpreter = analyser.comptime_interpreter;
        const old_bindings = analyser.generic_bindings;
        analyser.comptime_interpreter = &child;
        analyser.generic_bindings = &child.bindings;
        defer {
            analyser.comptime_interpreter = old_interpreter;
            analyser.generic_bindings = old_bindings;
        }
        const result: Flow = switch (flow) {
            .next => blk: {
                const coerced = try child.coerceFromSource(
                    info.handle,
                    return_type,
                    Type.fromIP(analyser, .void_type, .void_value),
                    null,
                    null,
                    child.optionalPayloadType(return_type) != null,
                ) orelse return .unknown;
                break :blk .{ .returned = .{ .value = coerced, .source_node = null } };
            },
            .returned => |result| blk: {
                if (child.containsOwnedReference(result.value, 0)) return .unknown;
                const coerced = try child.coerceFromSource(
                    info.handle,
                    return_type,
                    result.value,
                    result.source_node,
                    null,
                    child.optionalPayloadType(return_type) != null,
                ) orelse if (is_type_function)
                    try return_type.instanceUnchecked(analyser)
                else
                    return .unknown;
                break :blk .{ .returned = .{ .value = coerced, .source_node = null } };
            },
            else => flow,
        };
        if (type_call_key) |key| {
            if (body_completed and self.budget.quota_effects == quota_effects_before_body and
                result == .returned and result.returned.value.is_type_val and
                isCacheableTypeCallValue(analyser, result.returned.value, 0))
            {
                try analyser.comptime_type_call_results.put(analyser.gpa, analyser.arena, key, result.returned.value);
            }
        }
        return result;
    }

    fn isCacheableTypeCallValue(analyser: *Analyser, value: Type, depth: u8) bool {
        if (depth == 64) return false;
        return switch (value.data) {
            // Semantic equality intentionally ignores display bindings and
            // reflected string provenance. Such values must retain their
            // own navigation metadata instead of sharing a call result.
            .container => |info| value.is_type_val and info.display_params.count() == 0 and for (info.bound_params.values()) |bound| {
                if (!isCacheableTypeCallValue(analyser, bound, depth + 1)) break false;
            } else true,
            .pointer => |info| value.is_type_val and isCacheableTypeCallValue(analyser, info.elem_ty.*, depth + 1),
            .array => |info| value.is_type_val and info.elem_count != null and isCacheableTypeCallValue(analyser, info.elem_ty.*, depth + 1),
            .vector => |info| value.is_type_val and isCacheableTypeCallValue(analyser, info.elem_ty.*, depth + 1),
            .optional, .union_tag => |child| value.is_type_val and isCacheableTypeCallValue(analyser, child.*, depth + 1),
            .tuple => |fields| value.is_type_val and for (fields.types) |field| {
                if (!isCacheableTypeCallValue(analyser, field, depth + 1)) break false;
            } else for (fields.values) |default| {
                if (default) |known| if (!isCacheableTypeCallValue(analyser, known, depth + 1)) break false;
            } else true,
            .error_union => |info| value.is_type_val and isCacheableTypeCallValue(analyser, info.payload.*, depth + 1) and
                if (info.error_set) |error_set| isCacheableTypeCallValue(analyser, error_set.*, depth + 1) else false,
            .function => |info| value.is_type_val and info.name != null and isCacheableTypeCallValue(analyser, info.container_type.*, depth + 1) and
                isCacheableTypeCallValue(analyser, info.return_value.*, depth + 1) and for (info.parameters) |parameter|
            {
                if (!isCacheableTypeCallValue(analyser, parameter.type, depth + 1)) break false;
            } else true,
            .ip_index => |payload| if (value.is_type_val)
                payload.index != null and payload.index != .unknown_type
            else if (Value.isKnown(value, analyser, depth)) switch (analyser.ip.zigTypeTag(payload.type) orelse return false) {
                .int, .comptime_int, .float, .comptime_float, .bool, .@"enum", .enum_literal, .null, .void, .error_set => true,
                else => false,
            } else false,
            .string_value => |info| info.source == null,
            .enum_value => |info| isCacheableTypeCallValue(analyser, info.enum_type.*, depth + 1),
            .comptime_value => |info| switch (info.data) {
                .array => |items| for (items) |item| {
                    if (!isCacheableTypeCallValue(analyser, item, depth + 1)) break false;
                } else true,
                .fields => |fields| for (fields) |field| {
                    if (!isCacheableTypeCallValue(analyser, field.value, depth + 1)) break false;
                } else true,
                .optional => |payload| if (payload) |item| isCacheableTypeCallValue(analyser, item, depth + 1) else true,
                .error_union => |result| switch (result) {
                    .payload, .failure => |item| isCacheableTypeCallValue(analyser, item, depth + 1),
                },
                .error_code => |item| isCacheableTypeCallValue(analyser, item, depth + 1),
                .reference, .pointee, .sequence, .numeric_pointer, .expression => false,
            },
            .type_info_value, .compile_error, .type_parameter, .anytype_parameter, .either => false,
        };
    }

    fn methodReceiverValue(self: *Interpreter, handle: *Handle, receiver: NodeReceiver, destination: Type) Error!?Type {
        const analyser = self.analyser;
        const source_type = try receiver.value.typeOf(analyser);
        const source = try source_type.instanceUnchecked(analyser);
        const expected = try destination.instanceUnchecked(analyser);
        if (expected.pointerSize(analyser) == .one and source.pointerSize(analyser) == null) {
            const target = receiver.target orelse if (destination.isConstPointerType(analyser) and
                Value.isKnown(receiver.value, analyser, 0))
                self.temporaryCaptureTarget(handle, receiver.node, receiver.value)
            else
                return null;
            const pointer = try self.captureTargetPointer(target, receiver.value, null) orelse return null;
            if (!destination.isConstPointerType(analyser) and (try pointer.typeOf(analyser)).isConstPointerType(analyser)) return null;
            return pointer;
        }
        if (expected.pointerSize(analyser) == null and source.pointerSize(analyser) == .one) {
            return analyser.resolveDerefType(receiver.value);
        }
        return receiver.value;
    }

    fn callValue(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!?Type {
        return switch (try self.invoke(handle, node)) {
            .returned => |result| result.value,
            else => null,
        };
    }

    fn call(self: *Interpreter, handle: *Handle, node: Ast.Node.Index) Error!Flow {
        return switch (try self.invoke(handle, node)) {
            .next, .returned => .next,
            else => .unknown,
        };
    }
};

test "comptime interpreter evaluation quota remains bounded and monotonic" {
    var budget: Interpreter.Budget = .{};
    budget.steps -= 10;

    budget.raiseQuota(0);
    budget.raiseQuota(10);
    try std.testing.expectEqual(Interpreter.default_step_quota, budget.quota);
    try std.testing.expectEqual(Interpreter.default_step_quota - 10, budget.steps);

    budget.raiseQuota(10_000);
    try std.testing.expectEqual(@as(usize, 10_000), budget.quota);
    try std.testing.expectEqual(@as(usize, 9_990), budget.steps);

    budget.raiseQuota(std.math.maxInt(u32));
    try std.testing.expectEqual(Interpreter.max_step_quota, budget.quota);
    try std.testing.expectEqual(Interpreter.max_step_quota - 10, budget.steps);
}

test "comptime field identity ignores lookup metadata and field order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const count = FieldIndex.minimum_fields + 4;
    const fields = try arena.alloc(Value.Field, count);
    const reordered = try arena.alloc(Value.Field, count);
    for (fields, 0..) |*entry, i| {
        entry.* = .{ .name = try std.fmt.allocPrint(arena, "field_{}", .{i}), .value = Type.unknown_type };
        reordered[count - 1 - i] = entry.*;
    }
    var original: Value = .{ .ty = Type.unknown_type, .data = .{ .fields = fields } };
    const other: Value = .{
        .ty = Type.unknown_type,
        .data = .{ .fields = reordered },
        .field_index = try FieldIndex.create(arena, reordered),
    };
    try std.testing.expect(original.eql(&other));
    try std.testing.expect(other.eql(&original));
    var original_hash: std.hash.Wyhash = .init(0);
    var other_hash: std.hash.Wyhash = .init(0);
    original.hash(&original_hash);
    other.hash(&other_hash);
    try std.testing.expectEqual(original_hash.final(), other_hash.final());
    original.field_index = try FieldIndex.create(arena, fields);
    try std.testing.expect(original.eql(&other));
    try std.testing.expectEqual(@as(?usize, null), original.fieldIndex("absent"));

    var changed = Type.unknown_type;
    changed.is_type_val = !changed.is_type_val;
    reordered[0].value = changed;
    try std.testing.expect(!original.eql(&other));
    try std.testing.expect(!other.eql(&original));
}
