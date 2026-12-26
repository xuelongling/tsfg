// SPDX-License-Identifier: MIT
//! ECS v3 Entity Relations (`Pair<Rel, Target>`), Acyclic Hierarchy Depth Bucketing
//! (`@hierarchy_propagate`), and Cycle-Safe Cascading Subtree `despawn`.
const std = @import("std");
const legacy = @import("legacy-world.zig");
const storage = @import("archetype-storage.zig");

const EcsError = legacy.EcsError;
const EntityHandle = legacy.EntityHandle;
const DynamicEcsWorld = storage.DynamicEcsWorld;

pub const REL_CHILD_OF: u32 = 1;
pub const REL_PREFAB_OF: u32 = 2;
pub const FIRST_CUSTOM_RELATION_ID: u32 = 16;

pub const RelationError = EcsError || error{
    HierarchyCycle,
    SelfRelation,
};

/// 64-bit composite pair key (high 32 bits = relation ID, low 32 bits = target slot/component ID).
pub const PairKey = packed struct(u64) {
    target: u32,
    relation: u32,
};

pub inline fn packPair(rel_id: u32, target: u32) u64 {
    return (@as(u64, rel_id) << 32) | @as(u64, target);
}

pub inline fn pairRelation(key: u64) u32 {
    return @truncate(key >> 32);
}

pub inline fn pairTarget(key: u64) u32 {
    return @truncate(key);
}

inline fn entityKey(e: EntityHandle) u64 {
    return (@as(u64, e.generation) << 32) | @as(u64, e.index);
}

pub const PairEdge = struct {
    rel_id: u32,
    target: EntityHandle,
};

pub const IncomingEdge = struct {
    subject: EntityHandle,
    rel_id: u32,
};

fn removeHandleOnce(list: *std.ArrayListUnmanaged(EntityHandle), h: EntityHandle) bool {
    for (list.items, 0..) |cur, i| {
        if (cur.index == h.index and cur.generation == h.generation) {
            _ = list.orderedRemove(i);
            return true;
        }
    }
    return false;
}

fn containsHandle(list: []const EntityHandle, h: EntityHandle) bool {
    for (list) |cur| {
        if (cur.index == h.index and cur.generation == h.generation) return true;
    }
    return false;
}

/// Generation-safe relation store with O(1) parent/children/depth queries and `ChildOf` cycle guard.
pub const RelationStore = struct {
    allocator: std.mem.Allocator,
    parent_by_child: std.AutoHashMapUnmanaged(u64, EntityHandle) = .empty,
    children_by_parent: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(EntityHandle)) = .empty,
    depth_by_entity: std.AutoHashMapUnmanaged(u64, u16) = .empty,
    pairs_by_subject: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(PairEdge)) = .empty,
    incoming_by_target: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(IncomingEdge)) = .empty,
    subjects_by_pair: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(EntityHandle)) = .empty,
    relation_tags: std.StringHashMapUnmanaged(u32) = .empty,
    next_custom_rel_id: u32 = FIRST_CUSTOM_RELATION_ID,

    pub fn init(allocator: std.mem.Allocator) RelationStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *RelationStore) void {
        var cit = self.children_by_parent.valueIterator();
        while (cit.next()) |list| list.deinit(self.allocator);
        self.children_by_parent.deinit(self.allocator);

        var pit = self.pairs_by_subject.valueIterator();
        while (pit.next()) |list| list.deinit(self.allocator);
        self.pairs_by_subject.deinit(self.allocator);

        var iit = self.incoming_by_target.valueIterator();
        while (iit.next()) |list| list.deinit(self.allocator);
        self.incoming_by_target.deinit(self.allocator);

        var sit = self.subjects_by_pair.valueIterator();
        while (sit.next()) |list| list.deinit(self.allocator);
        self.subjects_by_pair.deinit(self.allocator);

        var rit = self.relation_tags.keyIterator();
        while (rit.next()) |k| self.allocator.free(k.*);
        self.relation_tags.deinit(self.allocator);

        self.parent_by_child.deinit(self.allocator);
        self.depth_by_entity.deinit(self.allocator);
    }

    /// Register or retrieve a custom relation tag ID (`>= FIRST_CUSTOM_RELATION_ID`).
    pub fn registerRelation(self: *RelationStore, name: []const u8) EcsError!u32 {
        if (name.len == 0) return error.InvalidSchema;
        if (std.mem.eql(u8, name, "ChildOf")) return REL_CHILD_OF;
        if (std.mem.eql(u8, name, "PrefabOf")) return REL_PREFAB_OF;
        if (self.relation_tags.get(name)) |existing| return existing;
        const id = self.next_custom_rel_id;
        const dup = self.allocator.dupe(u8, name) catch return error.OutOfMemory;
        self.relation_tags.put(self.allocator, dup, id) catch {
            self.allocator.free(dup);
            return error.OutOfMemory;
        };
        self.next_custom_rel_id += 1;
        return id;
    }

    pub fn findRelation(self: *const RelationStore, name: []const u8) ?u32 {
        if (std.mem.eql(u8, name, "ChildOf")) return REL_CHILD_OF;
        if (std.mem.eql(u8, name, "PrefabOf")) return REL_PREFAB_OF;
        return self.relation_tags.get(name);
    }

    /// True iff `ancestor` appears strictly or non-strictly above `node` along `ChildOf` links.
    fn wouldCreateChildCycle(self: *const RelationStore, child: EntityHandle, candidate_parent: EntityHandle) bool {
        var cur = candidate_parent;
        var steps: usize = 0;
        const max_steps = self.parent_by_child.count() + 1;
        while (steps <= max_steps) : (steps += 1) {
            if (cur.index == child.index and cur.generation == child.generation) return true;
            cur = self.parent_by_child.get(entityKey(cur)) orelse return false;
        }
        return true;
    }

    fn recomputeSubtreeDepth(self: *RelationStore, root: EntityHandle) EcsError!void {
        var queue: std.ArrayListUnmanaged(EntityHandle) = .empty;
        defer queue.deinit(self.allocator);
        queue.append(self.allocator, root) catch return error.OutOfMemory;

        var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer visited.deinit(self.allocator);

        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const node = queue.items[head];
            const nk = entityKey(node);
            if (visited.contains(nk)) continue;
            visited.put(self.allocator, nk, {}) catch return error.OutOfMemory;

            const d: u16 = if (self.parent_by_child.get(nk)) |p|
                (self.depth_by_entity.get(entityKey(p)) orelse 0) +| 1
            else
                0;
            self.depth_by_entity.put(self.allocator, nk, d) catch return error.OutOfMemory;

            if (self.children_by_parent.get(nk)) |children| {
                for (children.items) |ch| {
                    if (!visited.contains(entityKey(ch))) {
                        queue.append(self.allocator, ch) catch return error.OutOfMemory;
                    }
                }
            }
        }
    }

    fn addGenericEdge(self: *RelationStore, subject: EntityHandle, rel_id: u32, target: EntityHandle) EcsError!void {
        const sk = entityKey(subject);
        const s_entry = self.pairs_by_subject.getOrPut(self.allocator, sk) catch return error.OutOfMemory;
        if (!s_entry.found_existing) s_entry.value_ptr.* = .empty;
        for (s_entry.value_ptr.items) |edge| {
            if (edge.rel_id == rel_id and edge.target.index == target.index and edge.target.generation == target.generation) {
                return;
            }
        }
        s_entry.value_ptr.append(self.allocator, .{ .rel_id = rel_id, .target = target }) catch return error.OutOfMemory;

        const pk = packPair(rel_id, target.index);
        const rev_entry = self.subjects_by_pair.getOrPut(self.allocator, pk) catch return error.OutOfMemory;
        if (!rev_entry.found_existing) rev_entry.value_ptr.* = .empty;
        if (!containsHandle(rev_entry.value_ptr.items, subject)) {
            rev_entry.value_ptr.append(self.allocator, subject) catch return error.OutOfMemory;
        }

        const tk = entityKey(target);
        const inc_entry = self.incoming_by_target.getOrPut(self.allocator, tk) catch return error.OutOfMemory;
        if (!inc_entry.found_existing) inc_entry.value_ptr.* = .empty;
        var found_inc = false;
        for (inc_entry.value_ptr.items) |inc| {
            if (inc.rel_id == rel_id and inc.subject.index == subject.index and inc.subject.generation == subject.generation) {
                found_inc = true;
                break;
            }
        }
        if (!found_inc) {
            inc_entry.value_ptr.append(self.allocator, .{ .subject = subject, .rel_id = rel_id }) catch return error.OutOfMemory;
        }
    }

    fn removeIncomingEntry(self: *RelationStore, target: EntityHandle, subject: EntityHandle, rel_id: u32) void {
        const tk = entityKey(target);
        if (self.incoming_by_target.getPtr(tk)) |incs| {
            for (incs.items, 0..) |inc, i| {
                if (inc.rel_id == rel_id and inc.subject.index == subject.index and inc.subject.generation == subject.generation) {
                    _ = incs.orderedRemove(i);
                    break;
                }
            }
            if (incs.items.len == 0) {
                incs.deinit(self.allocator);
                _ = self.incoming_by_target.remove(tk);
            }
        }
    }

    fn removeGenericEdge(self: *RelationStore, subject: EntityHandle, rel_id: u32, target: EntityHandle) void {
        const sk = entityKey(subject);
        if (self.pairs_by_subject.getPtr(sk)) |edges| {
            for (edges.items, 0..) |edge, i| {
                if (edge.rel_id == rel_id and edge.target.index == target.index and edge.target.generation == target.generation) {
                    _ = edges.orderedRemove(i);
                    break;
                }
            }
            if (edges.items.len == 0) {
                edges.deinit(self.allocator);
                _ = self.pairs_by_subject.remove(sk);
            }
        }
        const pk = packPair(rel_id, target.index);
        if (self.subjects_by_pair.getPtr(pk)) |subs| {
            _ = removeHandleOnce(subs, subject);
            if (subs.items.len == 0) {
                subs.deinit(self.allocator);
                _ = self.subjects_by_pair.remove(pk);
            }
        }
        self.removeIncomingEntry(target, subject, rel_id);
    }

    /// Attach `Pair<rel_id, target>` to `subject`. Rejects cycles and self-parenting for `REL_CHILD_OF`.
    pub fn addPair(
        self: *RelationStore,
        world: *const DynamicEcsWorld,
        subject: EntityHandle,
        rel_id: u32,
        target: EntityHandle,
    ) RelationError!void {
        _ = try world.validateEntity(subject);
        _ = try world.validateEntity(target);
        if (rel_id == 0) return error.InvalidSchema;

        if (rel_id == REL_CHILD_OF) {
            if (subject.index == target.index and subject.generation == target.generation) {
                return error.SelfRelation;
            }
            if (self.wouldCreateChildCycle(subject, target)) {
                return error.HierarchyCycle;
            }

            // Detach previous parent cleanly when reparenting.
            const sk = entityKey(subject);
            if (self.parent_by_child.get(sk)) |old_parent| {
                if (old_parent.index == target.index and old_parent.generation == target.generation) return;
                self.removeChildLink(old_parent, subject);
                self.removeGenericEdge(subject, REL_CHILD_OF, old_parent);
            }

            const tk = entityKey(target);
            if (!self.depth_by_entity.contains(tk)) {
                self.depth_by_entity.put(self.allocator, tk, 0) catch return error.OutOfMemory;
            }
            self.parent_by_child.put(self.allocator, sk, target) catch return error.OutOfMemory;

            const c_entry = self.children_by_parent.getOrPut(self.allocator, tk) catch return error.OutOfMemory;
            if (!c_entry.found_existing) c_entry.value_ptr.* = .empty;
            if (!containsHandle(c_entry.value_ptr.items, subject)) {
                c_entry.value_ptr.append(self.allocator, subject) catch return error.OutOfMemory;
            }
            try self.addGenericEdge(subject, REL_CHILD_OF, target);
            try self.recomputeSubtreeDepth(subject);
            return;
        }

        try self.addGenericEdge(subject, rel_id, target);
    }

    fn removeChildLink(self: *RelationStore, parent: EntityHandle, child: EntityHandle) void {
        const pk = entityKey(parent);
        if (self.children_by_parent.getPtr(pk)) |children| {
            _ = removeHandleOnce(children, child);
            if (children.items.len == 0) {
                children.deinit(self.allocator);
                _ = self.children_by_parent.remove(pk);
            }
        }
    }

    /// Detach `Pair<rel_id, target>` from `subject`.
    pub fn removePair(self: *RelationStore, subject: EntityHandle, rel_id: u32, target: EntityHandle) EcsError!void {
        if (rel_id == REL_CHILD_OF) {
            const sk = entityKey(subject);
            if (self.parent_by_child.get(sk)) |p| {
                if (p.index == target.index and p.generation == target.generation) {
                    _ = self.parent_by_child.remove(sk);
                    self.removeChildLink(p, subject);
                    self.removeGenericEdge(subject, REL_CHILD_OF, target);
                    try self.recomputeSubtreeDepth(subject);
                }
            }
            return;
        }
        self.removeGenericEdge(subject, rel_id, target);
    }

    pub fn hasPair(self: *const RelationStore, subject: EntityHandle, rel_id: u32, target: EntityHandle) bool {
        const edges = self.pairs_by_subject.get(entityKey(subject)) orelse return false;
        for (edges.items) |edge| {
            if (edge.rel_id == rel_id and edge.target.index == target.index and edge.target.generation == target.generation) {
                return true;
            }
        }
        return false;
    }

    /// O(1) parent lookup for `ChildOf` hierarchy.
    pub fn getParent(self: *const RelationStore, child: EntityHandle) ?EntityHandle {
        return self.parent_by_child.get(entityKey(child));
    }

    /// O(1) direct children slice lookup for `ChildOf` hierarchy.
    pub fn getChildren(self: *const RelationStore, parent: EntityHandle) []const EntityHandle {
        const list = self.children_by_parent.get(entityKey(parent)) orelse return &.{};
        return list.items;
    }

    /// O(1) topological depth (`0` for root entities).
    pub fn getDepth(self: *const RelationStore, entity: EntityHandle) u16 {
        return self.depth_by_entity.get(entityKey(entity)) orelse 0;
    }

    /// All outgoing relation pairs attached to `subject`.
    pub fn getPairs(self: *const RelationStore, subject: EntityHandle) []const PairEdge {
        const list = self.pairs_by_subject.get(entityKey(subject)) orelse return &.{};
        return list.items;
    }

    /// Collect all live subjects carrying `Pair<rel_id, target>` (generation-checked).
    pub fn collectSubjects(
        self: *const RelationStore,
        allocator: std.mem.Allocator,
        rel_id: u32,
        target: EntityHandle,
        out: *std.ArrayListUnmanaged(EntityHandle),
    ) EcsError!void {
        const list = self.subjects_by_pair.get(packPair(rel_id, target.index)) orelse return;
        for (list.items) |subj| {
            if (self.hasPair(subj, rel_id, target)) {
                out.append(allocator, subj) catch return error.OutOfMemory;
            }
        }
    }

    /// Remove all outgoing and incoming `ChildOf`/relation links referencing `entity`.
    pub fn removeAllForEntity(self: *RelationStore, entity: EntityHandle) void {
        const ek = entityKey(entity);

        if (self.parent_by_child.fetchRemove(ek)) |kv| {
            self.removeChildLink(kv.value, entity);
        }

        if (self.children_by_parent.fetchRemove(ek)) |kv| {
            var children = kv.value;
            defer children.deinit(self.allocator);
            for (children.items) |ch| {
                const ck = entityKey(ch);
                _ = self.parent_by_child.remove(ck);
                self.removeGenericEdge(ch, REL_CHILD_OF, entity);
                self.recomputeSubtreeDepth(ch) catch {};
            }
        }

        if (self.pairs_by_subject.fetchRemove(ek)) |kv| {
            var edges = kv.value;
            defer edges.deinit(self.allocator);
            for (edges.items) |edge| {
                const pk = packPair(edge.rel_id, edge.target.index);
                if (self.subjects_by_pair.getPtr(pk)) |subs| {
                    _ = removeHandleOnce(subs, entity);
                    if (subs.items.len == 0) {
                        subs.deinit(self.allocator);
                        _ = self.subjects_by_pair.remove(pk);
                    }
                }
                self.removeIncomingEntry(edge.target, entity, edge.rel_id);
            }
        }

        if (self.incoming_by_target.fetchRemove(ek)) |kv| {
            var incs = kv.value;
            defer incs.deinit(self.allocator);
            for (incs.items) |inc| {
                const sk = entityKey(inc.subject);
                if (self.pairs_by_subject.getPtr(sk)) |edges| {
                    for (edges.items, 0..) |edge, i| {
                        if (edge.rel_id == inc.rel_id and edge.target.index == entity.index and edge.target.generation == entity.generation) {
                            _ = edges.orderedRemove(i);
                            break;
                        }
                    }
                    if (edges.items.len == 0) {
                        edges.deinit(self.allocator);
                        _ = self.pairs_by_subject.remove(sk);
                    }
                }
                const pk = packPair(inc.rel_id, entity.index);
                if (self.subjects_by_pair.getPtr(pk)) |subs| {
                    _ = removeHandleOnce(subs, inc.subject);
                    if (subs.items.len == 0) {
                        subs.deinit(self.allocator);
                        _ = self.subjects_by_pair.remove(pk);
                    }
                }
            }
        }

        _ = self.depth_by_entity.remove(ek);
    }
};

// ============================================================================
// Topological Depth-Bucketed `@hierarchy_propagate` Traversal
// ============================================================================
pub const DepthBuckets = struct {
    allocator: std.mem.Allocator,
    buckets: [][]EntityHandle,

    pub fn build(
        allocator: std.mem.Allocator,
        world: *const DynamicEcsWorld,
        rel_store: *const RelationStore,
    ) EcsError!DepthBuckets {
        var max_depth: usize = 0;
        var has_any = false;
        var dit = rel_store.depth_by_entity.iterator();
        while (dit.next()) |entry| {
            const k = entry.key_ptr.*;
            const h = EntityHandle{
                .index = @truncate(k),
                .generation = @truncate(k >> 32),
            };
            _ = world.validateEntity(h) catch continue;
            has_any = true;
            if (entry.value_ptr.* > max_depth) max_depth = entry.value_ptr.*;
        }
        if (!has_any) {
            return .{ .allocator = allocator, .buckets = &.{} };
        }

        const lists = allocator.alloc(std.ArrayListUnmanaged(EntityHandle), max_depth + 1) catch return error.OutOfMemory;
        for (lists) |*l| l.* = .empty;
        errdefer {
            for (lists) |*l| l.deinit(allocator);
            allocator.free(lists);
        }

        var it = rel_store.depth_by_entity.iterator();
        while (it.next()) |entry| {
            const k = entry.key_ptr.*;
            const h = EntityHandle{
                .index = @truncate(k),
                .generation = @truncate(k >> 32),
            };
            _ = world.validateEntity(h) catch continue;
            lists[entry.value_ptr.*].append(allocator, h) catch return error.OutOfMemory;
        }

        const out = allocator.alloc([]EntityHandle, max_depth + 1) catch return error.OutOfMemory;
        for (lists, 0..) |*l, d| {
            std.mem.sort(EntityHandle, l.items, {}, struct {
                fn lessThan(_: void, a: EntityHandle, b: EntityHandle) bool {
                    return a.index < b.index;
                }
            }.lessThan);
            out[d] = l.toOwnedSlice(allocator) catch return error.OutOfMemory;
        }
        allocator.free(lists);
        return .{ .allocator = allocator, .buckets = out };
    }

    pub fn deinit(self: *DepthBuckets) void {
        for (self.buckets) |b| self.allocator.free(b);
        if (self.buckets.len > 0) self.allocator.free(self.buckets);
    }

    pub fn maxDepth(self: *const DepthBuckets) usize {
        return if (self.buckets.len == 0) 0 else self.buckets.len - 1;
    }

    pub fn entitiesAtDepth(self: *const DepthBuckets, depth: usize) []const EntityHandle {
        if (depth >= self.buckets.len) return &.{};
        return self.buckets[depth];
    }
};

pub const PropagationStats = struct {
    buckets_visited: usize = 0,
    entities_visited: usize = 0,
    max_depth: usize = 0,
};

pub const HierarchyVisitFn = *const fn (
    ctx: ?*anyopaque,
    world: *DynamicEcsWorld,
    rel_store: *const RelationStore,
    entity: EntityHandle,
    parent: ?EntityHandle,
    depth: u16,
) EcsError!void;

/// Traverse `buckets` strictly from depth `0` to `maxDepth`, guaranteeing every parent is
/// updated before all of its descendants (`@hierarchy_propagate`).
pub fn propagateHierarchy(
    world: *DynamicEcsWorld,
    rel_store: *const RelationStore,
    buckets: *const DepthBuckets,
    ctx: ?*anyopaque,
    visit_fn: HierarchyVisitFn,
) EcsError!PropagationStats {
    var stats = PropagationStats{ .max_depth = buckets.maxDepth() };
    for (buckets.buckets, 0..) |slice, depth| {
        if (slice.len == 0) continue;
        stats.buckets_visited += 1;
        for (slice) |e| {
            const parent = rel_store.getParent(e);
            try visit_fn(ctx, world, rel_store, e, parent, @intCast(depth));
            stats.entities_visited += 1;
        }
    }
    return stats;
}

pub const CascadeDespawnResult = struct {
    despawned_count: usize = 0,
};

/// Cycle-safe cascading despawn removing `root` and all `ChildOf` descendants leaves-first,
/// cleaning up every associated relation pair in `rel_store`.
pub fn despawnCascade(
    world: *DynamicEcsWorld,
    rel_store: *RelationStore,
    root: EntityHandle,
) EcsError!CascadeDespawnResult {
    _ = try world.validateEntity(root);

    const NodeDepth = struct { handle: EntityHandle, depth: u16 };
    var queue: std.ArrayListUnmanaged(NodeDepth) = .empty;
    defer queue.deinit(world.allocator);
    var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer visited.deinit(world.allocator);

    try queue.append(world.allocator, .{ .handle = root, .depth = rel_store.getDepth(root) });
    try visited.put(world.allocator, entityKey(root), {});

    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const cur = queue.items[head];
        for (rel_store.getChildren(cur.handle)) |ch| {
            const ck = entityKey(ch);
            if (visited.contains(ck)) continue;
            try visited.put(world.allocator, ck, {});
            try queue.append(world.allocator, .{ .handle = ch, .depth = cur.depth +| 1 });
        }
    }

    // Despawn deepest descendants first so parent-child edges tear down deterministically.
    std.mem.sort(NodeDepth, queue.items, {}, struct {
        fn lessThan(_: void, a: NodeDepth, b: NodeDepth) bool {
            if (a.depth != b.depth) return a.depth > b.depth;
            return a.handle.index > b.handle.index;
        }
    }.lessThan);

    var count: usize = 0;
    for (queue.items) |nd| {
        rel_store.removeAllForEntity(nd.handle);
        if (world.validateEntity(nd.handle)) |_| {
            try world.despawn(nd.handle);
            count += 1;
        } else |_| {}
    }
    return .{ .despawned_count = count };
}

// ============================================================================
// Unit Tests
// ============================================================================
test "PairKey packing, ChildOf cycle rejection, depth propagation, and cascading despawn" {
    const allocator = std.testing.allocator;
    var world = DynamicEcsWorld.init(allocator);
    defer world.deinit();
    var rels = RelationStore.init(allocator);
    defer rels.deinit();

    const pk = packPair(REL_CHILD_OF, 123);
    try std.testing.expectEqual(REL_CHILD_OF, pairRelation(pk));
    try std.testing.expectEqual(@as(u32, 123), pairTarget(pk));

    const world_tf = try world.registerComponentSchema("WorldTf", &.{
        .{ .name = "value", .kind = .i32 },
    });
    const m = DynamicEcsWorld.maskFor(world_tf);

    const root = try world.spawn(m);
    const child_a = try world.spawn(m);
    const child_b = try world.spawn(m);
    const grand = try world.spawn(m);
    const prefab_tag = try world.spawn(m);
    const custom_rel = try rels.registerRelation("Follows");

    try world.setFieldI32(root, world_tf, 0, 10);
    try world.setFieldI32(child_a, world_tf, 0, 5);
    try world.setFieldI32(child_b, world_tf, 0, 7);
    try world.setFieldI32(grand, world_tf, 0, 3);

    try rels.addPair(&world, child_a, REL_CHILD_OF, root);
    try rels.addPair(&world, child_b, REL_CHILD_OF, root);
    try rels.addPair(&world, grand, REL_CHILD_OF, child_a);
    try rels.addPair(&world, child_a, REL_PREFAB_OF, prefab_tag);
    try rels.addPair(&world, child_b, custom_rel, grand);

    try std.testing.expectEqual(@as(u16, 0), rels.getDepth(root));
    try std.testing.expectEqual(@as(u16, 1), rels.getDepth(child_a));
    try std.testing.expectEqual(@as(u16, 2), rels.getDepth(grand));
    try std.testing.expectEqual(@as(usize, 2), rels.getChildren(root).len);
    try std.testing.expect(rels.hasPair(child_a, REL_PREFAB_OF, prefab_tag));
    try std.testing.expect(rels.hasPair(child_b, custom_rel, grand));

    // Self-parent and multi-hop cycle rejection
    try std.testing.expectError(error.SelfRelation, rels.addPair(&world, root, REL_CHILD_OF, root));
    try std.testing.expectError(error.HierarchyCycle, rels.addPair(&world, root, REL_CHILD_OF, grand));
    try std.testing.expectError(error.HierarchyCycle, rels.addPair(&world, child_a, REL_CHILD_OF, grand));

    // Depth-bucketed propagation guarantees parent computed before children
    var buckets = try DepthBuckets.build(allocator, &world, &rels);
    defer buckets.deinit();

    const VisitCtx = struct {
        tf_id: u32,
        last_depth: u16 = 0,
        order_ok: bool = true,
        fn visit(
            raw: ?*anyopaque,
            w: *DynamicEcsWorld,
            rs: *const RelationStore,
            e: EntityHandle,
            parent: ?EntityHandle,
            depth: u16,
        ) EcsError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (depth < self.last_depth) self.order_ok = false;
            self.last_depth = depth;
            _ = rs;
            if (parent) |p| {
                const pv = try w.getFieldI32(p, self.tf_id, 0);
                const cv = try w.getFieldI32(e, self.tf_id, 0);
                try w.setFieldI32(e, self.tf_id, 0, pv + cv);
            }
        }
    };
    var vctx = VisitCtx{ .tf_id = world_tf };
    const pstats = try propagateHierarchy(&world, &rels, &buckets, &vctx, VisitCtx.visit);
    try std.testing.expect(vctx.order_ok);
    try std.testing.expectEqual(@as(usize, 3), pstats.buckets_visited);
    try std.testing.expectEqual(@as(usize, 4), pstats.entities_visited);
    try std.testing.expectEqual(@as(i32, 15), try world.getFieldI32(child_a, world_tf, 0));
    try std.testing.expectEqual(@as(i32, 17), try world.getFieldI32(child_b, world_tf, 0));
    try std.testing.expectEqual(@as(i32, 18), try world.getFieldI32(grand, world_tf, 0));

    // Cascading despawn removes child_a + grand, leaves root + child_b intact
    const dstats = try despawnCascade(&world, &rels, child_a);
    try std.testing.expectEqual(@as(usize, 2), dstats.despawned_count);
    try std.testing.expectError(error.StaleEntity, world.validateEntity(child_a));
    try std.testing.expectError(error.StaleEntity, world.validateEntity(grand));
    try std.testing.expectEqual(@as(usize, 1), rels.getChildren(root).len);
    try std.testing.expect(!rels.hasPair(child_a, REL_PREFAB_OF, prefab_tag));
    _ = try world.validateEntity(root);
    _ = try world.validateEntity(child_b);

    // Removing a target entity purges all non-ChildOf incoming edges pointing at it.
    const observer = try world.spawn(m);
    try rels.addPair(&world, observer, custom_rel, child_b);
    try std.testing.expect(rels.hasPair(observer, custom_rel, child_b));
    rels.removeAllForEntity(child_b);
    try std.testing.expect(!rels.hasPair(observer, custom_rel, child_b));
    var subs: std.ArrayListUnmanaged(EntityHandle) = .empty;
    defer subs.deinit(allocator);
    try rels.collectSubjects(allocator, custom_rel, child_b, &subs);
    try std.testing.expectEqual(@as(usize, 0), subs.items.len);
    try std.testing.expectEqual(@as(usize, 0), rels.incoming_by_target.count());
}
