//! A thread-safe container for all document related state like zig source files including `build.zig`.

const std = @import("std");
const builtin = @import("builtin");
const Uri = @import("Uri.zig");
const analysis = @import("analysis.zig");
const offsets = @import("offsets.zig");
const response_buffer = @import("response_buffer.zig");
const log = std.log.scoped(.store);
const lsp = @import("lsp");
const Ast = std.zig.Ast;
const BuildAssociatedConfig = @import("BuildAssociatedConfig.zig");
pub const BuildConfig = @import("build_runner/shared.zig").BuildConfig;
const tracy = @import("tracy");
const translate_c = @import("translate_c.zig");
const DocumentScope = @import("DocumentScope.zig");
const DiagnosticsCollection = @import("DiagnosticsCollection.zig");
const TrigramStore = @import("TrigramStore.zig");
const multi_array_list = @import("multi_array_list.zig");
const AnalysisArena = @import("document_store/AnalysisArena.zig");

const DocumentStore = @This();

// Small documents quickly stabilize in SmpAllocator's per-thread size classes.
// Medium and large documents produce enough varied allocations to retain slabs,
// so give their AST and derived indexes one reclaimable arena instead.
const document_arena_min_source_size = @max(std.heap.page_size_max, 64 * 1024);

fn useDocumentAnalysisArena(source_size: usize) bool {
    return source_size >= document_arena_min_source_size;
}

test useDocumentAnalysisArena {
    try std.testing.expect(!useDocumentAnalysisArena(document_arena_min_source_size - 1));
    try std.testing.expect(useDocumentAnalysisArena(document_arena_min_source_size));
}

io: std.Io,
allocator: std.mem.Allocator,
/// When set, medium and large documents keep their AST and derived indexes in
/// one arena backed by this allocator. Source text and import metadata continue
/// to use `allocator`.
document_arena_backing_allocator: ?std.mem.Allocator = null,
/// the DocumentStore assumes that `config` is not modified while calling one of its functions.
config: Config,
mutex: std.Io.Mutex = .init,
wait_group: if (supports_build_system) std.Io.Group else void = if (supports_build_system) .init else {},
handles: Uri.ArrayHashMap(*Handle.Future) = .empty,
/// Resolved wide field-name lists, keyed by document bytes and source node.
/// The names borrow the document source identified by the key.
string_list_cache: std.HashMapUnmanaged(StringListCacheKey, CachedStringList, StringListCacheKey.Context, 80) = .empty,
/// Zeroed field-attribute arrays for wide all-empty attribute lists.
struct_attribute_cache: std.HashMapUnmanaged(StringListCacheKey, CachedStructAttributes, StringListCacheKey.Context, 80) = .empty,
/// Resolved field type lists for wide type tuples.
tuple_type_cache: std.HashMapUnmanaged(StringListCacheKey, CachedTupleTypes, StringListCacheKey.Context, 80) = .empty,
/// Resolved field alignment lists for wide union attribute tuples.
union_alignment_cache: std.HashMapUnmanaged(StringListCacheKey, []const u16, StringListCacheKey.Context, 80) = .empty,
/// Generated-field metadata shared across requests. The arrays point at
/// persistent pool data and are keyed by the container's type index.
generated_field_cache: std.AutoHashMapUnmanaged(u32, []const analysis.GeneratedField) = .empty,
/// Rendered field details for generated containers, keyed by type index.
generated_detail_cache: std.AutoHashMapUnmanaged(u32, CachedGeneratedDetails) = .empty,
/// Encoded semantic tokens, valid for one analysis generation and encoding.
semantic_tokens_cache: std.HashMapUnmanaged(StringListCacheKey, []const u32, StringListCacheKey.Context, 80) = .empty,
/// Document symbol trees, valid for one analysis generation and encoding.
document_symbols_cache: std.HashMapUnmanaged(StringListCacheKey, []const lsp.types.DocumentSymbol, StringListCacheKey.Context, 80) = .empty,
/// Folding ranges, valid for one analysis generation and encoding.
folding_ranges_cache: std.HashMapUnmanaged(StringListCacheKey, []const lsp.types.FoldingRange, StringListCacheKey.Context, 80) = .empty,
/// Inlay hints, valid for one analysis generation, encoding, and range.
inlay_hints_cache: std.HashMapUnmanaged(RangedCacheKey, CachedInlayHints, RangedCacheKey.Context, 80) = .empty,
/// Encoded semantic tokens for a requested range, keyed like inlay hints.
semantic_tokens_range_cache: std.HashMapUnmanaged(RangedCacheKey, []const u32, RangedCacheKey.Context, 80) = .empty,
/// Document highlights for the symbol under the cursor. Cursor moves within
/// the same symbol reuse the ranges collected for the document version.
highlight_cache: std.HashMapUnmanaged(HighlightCacheKey, []const lsp.types.DocumentHighlight, HighlightCacheKey.Context, 80) = .empty,
/// Reference locations for one symbol and document version.
references_cache: std.HashMapUnmanaged(ReferencesCacheKey, []const CachedReferenceLocation, ReferencesCacheKey.Context, 80) = .empty,
/// Runtime-safety verdicts for union declarations. The value is optional
/// because resolution can fail to determine the build mode.
union_safety_cache: std.HashMapUnmanaged(StringListCacheKey, ?bool, StringListCacheKey.Context, 80) = .empty,
/// Interned return types of type functions, valid for one analysis
/// generation. The value lives in the intern pool.
type_function_result_cache: std.HashMapUnmanaged(StringListCacheKey, CachedTypeFunctionResult, StringListCacheKey.Context, 80) = .empty,
/// Resolved field-access types, reused by repeated completion requests at the
/// same cursor. Only intern-pool results with persistent generated metadata
/// are stored.
field_access_type_cache: std.HashMapUnmanaged(FieldAccessTypeCacheKey, CachedTypeFunctionResult, FieldAccessTypeCacheKey.Context, 80) = .empty,
/// Syntax-only verdict on whether a function body needs comptime evaluation.
needs_evaluation_cache: std.HashMapUnmanaged(StringListCacheKey, bool, StringListCacheKey.Context, 80) = .empty,
build_files: if (supports_build_system) Uri.ArrayHashMap(*BuildFile) else void = if (supports_build_system) .empty else {},
cimports: if (supports_build_system) std.array_hash_map.Auto(CImportHash, translate_c.Result) else void = if (supports_build_system) .empty else {},
diagnostics_collection: *DiagnosticsCollection,
builds_in_progress: std.atomic.Value(i32) = .init(0),
/// Incremented whenever a document, build configuration, or server config
/// changes, so cached analysis results keyed by it cannot go stale.
analysis_generation: std.atomic.Value(u32) = .init(0),
/// Assigns handles an identity that survives arena reuse and address reuse.
next_handle_id: std.atomic.Value(u64) = .init(0),
/// Per-token semantic token classes for one structural version of a document.
token_classifications: std.ArrayListUnmanaged(CachedTokenClassification) = .empty,
/// Inlay hints of one node run for one structural version of a document.
inlay_hint_tokens: std.ArrayListUnmanaged(CachedInlayHintTokens) = .empty,
/// Document symbols for one structural version of a document.
document_symbol_tokens: std.ArrayListUnmanaged(CachedDocumentSymbols) = .empty,
/// Highlight occurrence tokens for one symbol of one structural version.
highlight_tokens: std.ArrayListUnmanaged(CachedHighlightTokens) = .empty,
/// Token-based folding ranges for one structural version of a document.
folding_range_tokens: std.ArrayListUnmanaged(CachedFoldingRangeTokens) = .empty,
transport: ?*lsp.Transport = null,
lsp_capabilities: struct {
    supports_work_done_progress: bool = false,
    supports_semantic_tokens_refresh: bool = false,
    supports_inlay_hints_refresh: bool = false,
} = .{},

pub const supports_build_system = std.process.can_spawn;

pub const StringListCacheKey = struct {
    uri_hash: u64,
    node: u32,
    /// The document source allocation the cached name slices point into.
    source_ptr: usize,
    source_len: usize,
    source_hash: u64,
    /// Additional context that changes the cached value, such as a builtin
    /// module's bytes.
    extra: u64 = 0,

    pub const Context = struct {
        pub fn hash(_: Context, key: StringListCacheKey) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            std.hash.autoHash(&hasher, key.uri_hash);
            std.hash.autoHash(&hasher, key.node);
            std.hash.autoHash(&hasher, key.source_ptr);
            std.hash.autoHash(&hasher, key.source_len);
            std.hash.autoHash(&hasher, key.source_hash);
            std.hash.autoHash(&hasher, key.extra);
            return hasher.final();
        }

        pub fn eql(_: Context, a: StringListCacheKey, b: StringListCacheKey) bool {
            return a.uri_hash == b.uri_hash and a.node == b.node and a.source_ptr == b.source_ptr and
                a.source_len == b.source_len and a.source_hash == b.source_hash and a.extra == b.extra;
        }
    };
};

pub const CachedStringList = struct {
    /// Borrowed name slices into the document source identified by the key.
    names: []const []const u8,
    interned: []const analysis.InternedName,
};

/// Document identity and analysis context plus the requested range. Used by
/// results that are computed for a viewport rather than the whole document.
pub const RangedCacheKey = struct {
    base: StringListCacheKey,
    range: lsp.types.Range,

    pub const Context = struct {
        pub fn hash(_: Context, key: RangedCacheKey) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            std.hash.autoHash(&hasher, key.base.uri_hash);
            std.hash.autoHash(&hasher, key.base.node);
            std.hash.autoHash(&hasher, key.base.source_ptr);
            std.hash.autoHash(&hasher, key.base.source_len);
            std.hash.autoHash(&hasher, key.base.source_hash);
            std.hash.autoHash(&hasher, key.base.extra);
            std.hash.autoHash(&hasher, key.range.start.line);
            std.hash.autoHash(&hasher, key.range.start.character);
            std.hash.autoHash(&hasher, key.range.end.line);
            std.hash.autoHash(&hasher, key.range.end.character);
            return hasher.final();
        }

        pub fn eql(_: Context, a: RangedCacheKey, b: RangedCacheKey) bool {
            return a.base.uri_hash == b.base.uri_hash and
                a.base.node == b.base.node and
                a.base.source_ptr == b.base.source_ptr and
                a.base.source_len == b.base.source_len and
                a.base.source_hash == b.base.source_hash and
                a.base.extra == b.base.extra and
                a.range.start.line == b.range.start.line and
                a.range.start.character == b.range.start.character and
                a.range.end.line == b.range.end.line and
                a.range.end.character == b.range.end.character;
        }
    };
};

pub const CachedStructAttributes = struct {
    alignments: []const u16,
    comptime_fields: []const bool,
};

/// Identifies the symbol under the cursor and the requested document
/// version for cached document highlights.
pub const HighlightCacheKey = struct {
    /// Hash of the URI of the file that declares the target symbol.
    target_uri_hash: u64,
    /// Name token of the target declaration in that file.
    name_token: u32,
    /// Number of declarations the cursor resolved to.
    target_count: u32,
    /// Global analysis generation; any document change invalidates the entry.
    generation: u32,
    encoding: u8,

    pub const Context = struct {
        pub fn hash(_: Context, key: HighlightCacheKey) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            std.hash.autoHash(&hasher, key.target_uri_hash);
            std.hash.autoHash(&hasher, key.name_token);
            std.hash.autoHash(&hasher, key.target_count);
            std.hash.autoHash(&hasher, key.generation);
            std.hash.autoHash(&hasher, key.encoding);
            return hasher.final();
        }

        pub fn eql(_: Context, a: HighlightCacheKey, b: HighlightCacheKey) bool {
            return a.target_uri_hash == b.target_uri_hash and
                a.name_token == b.name_token and
                a.target_count == b.target_count and
                a.generation == b.generation and
                a.encoding == b.encoding;
        }
    };
};

/// Identifies the symbol and document version for cached references.
pub const ReferencesCacheKey = struct {
    /// Hash of the URI of the file that declares the target symbol.
    target_uri_hash: u64,
    /// Name token of the target declaration in that file.
    name_token: u32,
    /// Number of declarations the cursor resolved to.
    target_count: u32,
    /// Global analysis generation; any document change invalidates the entry.
    generation: u32,
    encoding: u8,
    include_decl: bool,

    pub const Context = struct {
        pub fn hash(_: Context, key: ReferencesCacheKey) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            std.hash.autoHash(&hasher, key.target_uri_hash);
            std.hash.autoHash(&hasher, key.name_token);
            std.hash.autoHash(&hasher, key.target_count);
            std.hash.autoHash(&hasher, key.generation);
            std.hash.autoHash(&hasher, key.encoding);
            std.hash.autoHash(&hasher, key.include_decl);
            return hasher.final();
        }

        pub fn eql(_: Context, a: ReferencesCacheKey, b: ReferencesCacheKey) bool {
            return a.target_uri_hash == b.target_uri_hash and
                a.name_token == b.name_token and
                a.target_count == b.target_count and
                a.generation == b.generation and
                a.encoding == b.encoding and
                a.include_decl == b.include_decl;
        }
    };
};

/// One cached reference location; the URI string is store-owned.
pub const CachedReferenceLocation = struct {
    uri: []u8,
    range: lsp.types.Range,
};

/// One cached token-based folding range (doc comments, imports, and nodes).
pub const CachedFoldingRange = struct {
    loc: offsets.Loc,
    kind: ?lsp.types.FoldingRange.Kind,
};

/// Token-based folding ranges for one structural document version. Line
/// comments and `//#region` markers are recomputed per request because they
/// depend on the source text; trivia-only edits append shifts here.
pub const CachedFoldingRangeTokens = struct {
    creation_id: u64,
    structural_generation: u32,
    /// Number of leading ranges that came from the doc-comment token loop.
    doc_comment_count: u32,
    ranges: []CachedFoldingRange,
    /// Byte length of every token, so replays do not re-scan token lexemes.
    token_lengths: []u32,
    shift_count: u8,
    shifts: [folding_range_shift_limit]FoldingRangeShift,
};

pub const FoldingRangeShift = struct {
    old_end: u32,
    delta: i32,
};

/// Highlight occurrence tokens for one target symbol and structural
/// document version.
pub const CachedHighlightTokens = struct {
    creation_id: u64,
    structural_generation: u32,
    target_uri_hash: u64,
    name_token: u32,
    target_count: u32,
    encoding: u8,
    tokens: []u32,
};

/// One cached document symbol, stored as tokens plus a copied detail string.
pub const CachedDocumentSymbol = struct {
    name_token: u32,
    first_token: u32,
    last_token: u32,
    kind: lsp.types.SymbolKind,
    child_count: u32,
    /// Slice into `CachedDocumentSymbols.strings`, or null.
    detail: ?[]const u8,
};

/// Document symbols of one structural document version in pre-order.
pub const CachedDocumentSymbols = struct {
    creation_id: u64,
    structural_generation: u32,
    root_count: u32,
    symbols: []CachedDocumentSymbol,
    strings: []u8,
};

/// One cached inlay hint, stored as the token that determines its position
/// plus its rendered strings.
pub const CachedInlayHintToken = struct {
    token: u32,
    index_kind: u8,
    kind: lsp.types.InlayHint.Kind,
    /// Slice into `CachedInlayHintTokens.strings`.
    label: []const u8,
    tooltip_kind: lsp.types.MarkupKind,
    /// Slice into `CachedInlayHintTokens.strings`, or null.
    tooltip_value: ?[]const u8,
};

/// Inlay hints for one node run of one structural document version. Hints
/// depend only on the walked nodes and the configuration, so trivia-only
/// edits can replay them by recomputing positions from the tokens.
pub const CachedInlayHintTokens = struct {
    creation_id: u64,
    structural_generation: u32,
    hover_kind: lsp.types.MarkupKind,
    encoding: offsets.Encoding,
    config_hash: u64,
    node_first: u32,
    node_last: u32,
    node_count: u32,
    hints: []CachedInlayHintToken,
    strings: []u8,
};

/// Semantic token classes for every token of one structural document version.
/// Token indices and tags survive trivia-only edits, so the classes can be
/// replayed without walking the tree or resolving symbols again.
pub const CachedTokenClassification = struct {
    creation_id: u64,
    structural_generation: u32,
    overlapping: bool,
    token_count: usize,
    /// Token index span the request covered; `types`/`mods` are offset by
    /// `valid_start`.
    valid_start: usize,
    valid_end: usize,
    /// One entry per token in the span: 0 means the token emits no semantic
    /// token, otherwise the token type plus one.
    types: []u8,
    mods: []u16,
    /// Byte length of each recorded token, so replays skip the lexeme scan.
    lengths: []u32,
    /// Emitted token indices in ascending order, so replays visit only them.
    tokens: []u32,
};

/// Cached inlay hints with their label and tooltip strings packed into one
/// store-owned block.
pub const CachedInlayHints = struct {
    hints: []const lsp.types.InlayHint,
    strings: []u8,
};

pub const CachedTupleTypes = struct {
    /// Persistent pointers into `values`.
    types: []const *const analysis.Type,
    values: []analysis.Type,
    /// Hash of the interned type indexes, reused by generated-container
    /// identity hashing.
    hash: u64 = 0,
};

/// Rendered detail and sort strings of a generated container, stored
/// contiguously.
pub const CachedGeneratedDetails = struct {
    bytes: []const u8,
    /// `starts[index]..starts[index + 1]` slices `bytes`.
    starts: []const usize,
    sort_bytes: []const u8,
    /// `sort_starts[index]..sort_starts[index + 1]` slices `sort_bytes`.
    sort_starts: []const usize,
};

/// Captured comptime bindings of an interpreted source container, stored by
/// token so the container type can be rebuilt without re-running the body.
pub const CachedContainerBindings = struct {
    /// Scope index of the container declaration in the function's file.
    scope: u32,
    count: u8,
    tokens: [max_cached_container_bindings]u32 = undefined,
    types: [max_cached_container_bindings]analysis.Type = undefined,
};

pub const max_cached_container_bindings = 4;

/// Cached type-function result plus the per-request state a generated
/// container needs when the creation is skipped.
pub const CachedTypeFunctionResult = struct {
    result: analysis.Type,
    union_safety: ?bool = null,
    has_union_safety: bool = false,
    /// Set when `result` is a source container rebuilt from these bindings.
    container_bindings: ?CachedContainerBindings = null,
};

/// Identifies one field access resolution: the cursor position, its edit
/// location, and the exact source allocation and analysis generation.
pub const FieldAccessTypeCacheKey = struct {
    uri_hash: u64,
    source_index: usize,
    loc_start: usize,
    loc_end: usize,
    source_ptr: usize,
    source_len: usize,
    source_hash: u64,
    generation: u32,

    pub const Context = struct {
        pub fn hash(_: Context, key: FieldAccessTypeCacheKey) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            std.hash.autoHash(&hasher, key.uri_hash);
            std.hash.autoHash(&hasher, key.source_index);
            std.hash.autoHash(&hasher, key.loc_start);
            std.hash.autoHash(&hasher, key.loc_end);
            std.hash.autoHash(&hasher, key.source_ptr);
            std.hash.autoHash(&hasher, key.source_len);
            std.hash.autoHash(&hasher, key.source_hash);
            std.hash.autoHash(&hasher, key.generation);
            return hasher.final();
        }

        pub fn eql(_: Context, a: FieldAccessTypeCacheKey, b: FieldAccessTypeCacheKey) bool {
            return a.uri_hash == b.uri_hash and a.source_index == b.source_index and
                a.loc_start == b.loc_start and a.loc_end == b.loc_end and
                a.source_ptr == b.source_ptr and a.source_len == b.source_len and
                a.source_hash == b.source_hash and a.generation == b.generation;
        }
    };
};

/// Bound on cached lists; stale entries from edits are dropped wholesale.
const string_list_cache_limit = 16;
/// Token payloads are large, so only a few document versions are retained.
const semantic_tokens_cache_limit = 4;
/// Symbol trees are large as well; keep the same small bound.
const document_symbols_cache_limit = 4;
/// Folding ranges are small, so more document versions can be retained.
const folding_ranges_cache_limit = 16;
/// Hints are requested per viewport range; a few recent ranges are enough.
const inlay_hints_cache_limit = 8;
const highlight_cache_limit = 16;
const references_cache_limit = 8;
const token_classification_cache_limit = 2;
const inlay_hint_token_cache_limit = 2;
const document_symbol_token_cache_limit = 2;
const highlight_token_cache_limit = 2;
const folding_range_token_cache_limit = 2;
pub const folding_range_shift_limit = 8;
const references_cache_max_locations = 4096;
/// Viewport requests repeat far more often than whole-document requests, and
/// copying a large result costs more than the recompute saves for them, so
/// only results up to this size are cached.
const inlay_hints_cache_max_hints = 512;
/// Range token payloads are small; a few viewport versions are enough.
const semantic_tokens_range_cache_limit = 8;

pub const Config = struct {
    environ_map: *const std.process.Environ.Map,
    zig_exe_path: ?[]const u8,
    zig_lib_dir: ?std.Build.Cache.Directory,
    build_runner_path: ?[]const u8,
    builtin_path: ?[]const u8,
    global_cache_dir: ?std.Build.Cache.Directory,
    wasi_preopens: switch (builtin.os.tag) {
        .wasi => std.process.Preopens,
        else => void,
    },
};

/// Represents a `build.zig`
pub const BuildFile = struct {
    uri: Uri,
    /// this build file may have an explicitly specified path to builtin.zig
    builtin_uri: ?Uri = null,
    /// config options extracted from zls.build.json
    build_associated_config: ?std.json.Parsed(BuildAssociatedConfig) = null,
    impl: struct {
        mutex: std.Io.Mutex = .init,
        initial_config_ready: std.Io.Event = .unset,
        build_runner_state: BuildRunnerState = .idle,
        version: u32 = 0,
        /// contains information extracted from running build.zig with a custom build runner
        /// e.g. include paths & packages
        /// TODO this field should not be nullable, callsites should await the build config to be resolved
        /// and then continue instead of dealing with missing information.
        config: ?std.json.Parsed(BuildConfig) = null,
    } = .{},

    const BuildRunnerState = enum {
        idle,
        running,
        running_but_already_invalidated,
    };

    pub fn tryLockConfig(self: *BuildFile, io: std.Io) ?BuildConfig {
        self.impl.mutex.lockUncancelable(io);
        return if (self.impl.config) |cfg| cfg.value else {
            self.impl.mutex.unlock(io);
            return null;
        };
    }

    /// Returns the initial build configuration with `impl.mutex` held.
    ///
    /// A freshly discovered build file is loaded asynchronously. Callers that
    /// need module mappings must wait for that first load instead of treating
    /// the transient absence of a configuration as a permanent miss.
    pub fn lockConfigAfterInitialLoad(self: *BuildFile, io: std.Io) std.Io.Cancelable!?BuildConfig {
        if (self.tryLockConfig(io)) |config| return config;
        try self.impl.initial_config_ready.wait(io);
        return self.tryLockConfig(io);
    }

    pub fn unlockConfig(self: *BuildFile, io: std.Io) void {
        self.impl.mutex.unlock(io);
    }

    /// Returns whether the `Uri` is a dependency of the given `BuildFile`.
    /// May return `.unknown` to indicate an inconclusive result because
    /// the required build config has not been resolved yet.
    ///
    /// **Thread safe** takes an exclusive lock
    fn isAssociatedWith(
        build_file: *BuildFile,
        uri: Uri,
        store: *DocumentStore,
    ) error{ Canceled, OutOfMemory }!union(enum) {
        unknown,
        no,
        /// Stores the `root_source_file`. Caller owns returned memory.
        yes: []const u8,
    } {
        const tracy_zone = tracy.trace(@src());
        defer tracy_zone.end();

        const allocator = store.allocator;
        const io = store.io;

        var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
        defer arena_allocator.deinit();

        const arena = arena_allocator.allocator();

        var module_root_source_file_paths: std.ArrayList([]const u8) = .empty;

        {
            const build_config = try build_file.lockConfigAfterInitialLoad(io) orelse return .unknown;
            defer build_file.unlockConfig(io);

            const module_paths = build_config.modules.map.keys();

            try module_root_source_file_paths.ensureUnusedCapacity(arena, module_paths.len);
            for (module_paths) |module_path| {
                module_root_source_file_paths.appendAssumeCapacity(try arena.dupe(u8, module_path));
            }
        }

        var found_uris: Uri.ArrayHashMap(void) = .empty;

        var i: usize = 0;

        for (module_root_source_file_paths.items) |root_source_file| {
            try found_uris.put(arena, try .fromPath(arena, root_source_file), {});

            while (i < found_uris.count()) : (i += 1) {
                const source_uri = found_uris.keys()[i];
                if (uri.eql(source_uri)) {
                    return .{ .yes = try allocator.dupe(u8, root_source_file) };
                }
                if (isInStd(source_uri)) continue;

                const handle = try store.getOrLoadHandle(source_uri) orelse continue;

                try found_uris.ensureUnusedCapacity(arena, handle.file_imports.len);
                for (handle.file_imports) |import_uri| found_uris.putAssumeCapacity(try import_uri.dupe(arena), {});
            }
        }

        return .no;
    }

    fn deinit(self: *BuildFile, allocator: std.mem.Allocator) void {
        self.uri.deinit(allocator);
        if (self.impl.config) |cfg| cfg.deinit();
        if (self.builtin_uri) |builtin_uri| builtin_uri.deinit(allocator);
        if (self.build_associated_config) |cfg| cfg.deinit();
    }
};

/// Represents a Zig source file.
pub const Handle = struct {
    uri: Uri,
    /// Unique across handle lifetimes; keys store-level per-document caches.
    creation_id: u64 = 0,
    /// Incremented whenever the parsed tree is replaced or its token content
    /// changes. Trivia-only edits keep it, so analysis results keyed by token
    /// index stay valid.
    structural_generation: u32 = 0,
    tree: Ast,
    /// List of every file that has been `@Import`ed. Does not include imported modules.
    file_imports: []const Uri,
    /// Contains one entry for every `@cImport` in the document
    cimports: std.MultiArrayList(CImportHandle),
    /// `true` if the document has been directly opened by the client i.e. with `textDocument/didOpen`
    /// `false` indicates the document only exists because it is a dependency of another document
    /// or has been closed with `textDocument/didClose`.
    lsp_synced: bool,
    document_scope: Lazy(DocumentScope, DocumentStoreContext) = .unset,
    /// Cached result of `getDocumentScope`, so repeated lookups in one request
    /// skip the lazy resource's mutex. Cleared whenever the tree is replaced.
    document_scope_cached: std.atomic.Value(?*const DocumentScope) = .init(null),
    /// When set, `getDocumentScope` uses this shared lazy instead of the
    /// handle-local one. Snapshot handles point at the cached tree's scope.
    document_scope_override: ?*DocumentScopeLazy = null,
    /// Line index for `tree.source` when it is shared with a cached snapshot.
    line_starts: ?[]const usize = null,
    /// Lazily built line index of `tree.source`, owned by this handle.
    line_index: LineIndex = .{},
    /// Lazily built hash of `tree.source`, reset whenever the tree changes.
    source_hash: SourceHash = .{},
    trigram_store: Lazy(TrigramStore, TrigramStoreContext) = .unset,

    /// private field
    impl: struct {
        store: *DocumentStore,
        lock: std.Io.Mutex = .init,
        has_tree_and_source: bool,
        analysis_arena: AnalysisArena = .none,
        /// The previous version's arena, kept so the next edit can reuse its
        /// backing chunks instead of re-faulting new pages.
        spare_analysis_arena: AnalysisArena = .none,

        associated_build_file: AssociatedBuildFile.State = .init,
        associated_compilation_units: GetAssociatedCompilationUnitsResult = .unresolved,
    },

    pub const LineIndex = struct {
        mutex: std.Io.Mutex = .init,
        /// Line starts for `tree.source`. The allocation may be larger than
        /// the slice so edits can patch it without reallocating.
        value: ?[]const usize = null,
        capacity: usize = 0,

        /// **Thread safe** builds the index once and shares it.
        pub fn get(index: *LineIndex, handle: *Handle) error{OutOfMemory}![]const usize {
            const store = handle.impl.store;
            index.mutex.lockUncancelable(store.io);
            defer index.mutex.unlock(store.io);
            if (index.value) |value| return value;
            const value = try offsets.lineStarts(store.allocator, handle.tree.source);
            index.value = value;
            index.capacity = value.len;
            return value;
        }

        fn deinit(index: *LineIndex, allocator: std.mem.Allocator) void {
            if (index.value) |value| allocator.free(value.ptr[0..index.capacity]);
            index.value = null;
            index.capacity = 0;
        }
    };

    /// Patches a built line index for an edit whose unchanged prefix ends at
    /// `prefix` and whose old changed region ends at `old_end`.
    fn patchLineStarts(
        allocator: std.mem.Allocator,
        index: *LineIndex,
        prefix: usize,
        old_end: usize,
        delta: i64,
        new_source: []const u8,
    ) error{OutOfMemory}!void {
        const old = index.value orelse return;
        var low: usize = 0;
        var high: usize = old.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (old[middle] <= prefix) low = middle + 1 else high = middle;
        }
        const keep = low; // starts at or before the change
        low = 0;
        high = old.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (old[middle] <= old_end) low = middle + 1 else high = middle;
        }
        const after = low; // starts after the old change end
        const new_end = @as(usize, @intCast(@as(i64, @intCast(old_end)) + delta));
        var added: usize = 0;
        for (new_source[prefix..new_end]) |byte| added += @intFromBool(byte == '\n');
        const new_len = keep + added + (old.len - after);
        const suffix_len = old.len - after;
        const suffix_start = keep + added;

        if (new_len > index.capacity) {
            const capacity = @max(new_len, index.capacity + index.capacity / 2 + 16);
            const patched = try allocator.alloc(usize, capacity);
            @memcpy(patched[0..keep], old[0..keep]);
            var write = keep;
            for (new_source[prefix..new_end], 0..) |byte, offset| {
                if (byte == '\n') {
                    patched[write] = prefix + offset + 1;
                    write += 1;
                }
            }
            for (old[after..], 0..) |start, offset| {
                patched[suffix_start + offset] = @intCast(@as(i64, @intCast(start)) + delta);
            }
            allocator.free(old.ptr[0..index.capacity]);
            index.value = patched[0..new_len];
            index.capacity = capacity;
            return;
        }

        // The patch fits the existing allocation; move the suffix first so the
        // scanned starts can be written without clobbering pending source
        // entries, then fill the gap.
        const patched = @constCast(old.ptr[0..index.capacity]);
        if (suffix_start > after) {
            var remaining = suffix_len;
            while (remaining > 0) {
                remaining -= 1;
                patched[suffix_start + remaining] = @intCast(@as(i64, @intCast(old[after + remaining])) + delta);
            }
        } else {
            for (0..suffix_len) |offset| {
                patched[suffix_start + offset] = @intCast(@as(i64, @intCast(old[after + offset])) + delta);
            }
        }
        var write = keep;
        for (new_source[prefix..new_end], 0..) |byte, offset| {
            if (byte == '\n') {
                patched[write] = prefix + offset + 1;
                write += 1;
            }
        }
        index.value = patched[0..new_len];
    }

    pub const SourceHash = struct {
        mutex: std.Io.Mutex = .init,
        value: ?u64 = null,

        /// **Thread safe** hashes the document source once per version.
        pub fn get(hash: *SourceHash, handle: *Handle) u64 {
            const store = handle.impl.store;
            hash.mutex.lockUncancelable(store.io);
            defer hash.mutex.unlock(store.io);
            if (hash.value) |value| return value;
            const value = std.hash.Wyhash.hash(0, handle.tree.source);
            hash.value = value;
            return value;
        }
    };

    /// Creates a short-lived handle for analysis that must not mutate document-store state.
    /// The caller owns `tree` and must deinitialize it after this handle is no longer used.
    pub fn initAnalysisSnapshot(original: *Handle, tree: Ast) Handle {
        return .{
            .uri = original.uri,
            .tree = tree,
            .file_imports = original.file_imports,
            .cimports = .empty,
            .lsp_synced = original.lsp_synced,
            .impl = .{
                .store = original.impl.store,
                .has_tree_and_source = false,
                .analysis_arena = .none,
            },
        };
    }

    pub fn deinitAnalysisSnapshot(snapshot: *Handle, allocator: std.mem.Allocator) void {
        snapshot.document_scope.deinit(allocator);
        snapshot.line_index.deinit(allocator);
        snapshot.trigram_store.deinit(allocator);
        snapshot.impl.associated_build_file.deinit(allocator);
        snapshot.impl.associated_compilation_units.deinit(allocator);
    }

    pub fn getDocumentScope(self: *Handle) error{OutOfMemory}!*const DocumentScope {
        if (self.document_scope_cached.load(.acquire)) |scope| return scope;
        const scope = if (self.document_scope_override) |lazy|
            try lazy.get(self)
        else
            try self.document_scope.get(self);
        self.document_scope_cached.store(scope, .release);
        return scope;
    }

    /// Returns the document scope if it has already been built. Snapshot
    /// handles may share the scope of a cached tree.
    pub fn getCachedDocumentScope(self: *Handle) *const DocumentScope {
        if (self.document_scope_override) |lazy| return lazy.getCached();
        return self.document_scope.getCached();
    }

    /// Line index for `tree.source`, from the snapshot cache when shared or
    /// built lazily for this handle.
    pub fn getLineStarts(self: *Handle) error{OutOfMemory}![]const usize {
        if (self.line_starts) |starts| return starts;
        return try self.line_index.get(self);
    }

    /// Hash of `tree.source`, computed once per document version.
    pub fn getSourceHash(self: *Handle) u64 {
        return self.source_hash.get(self);
    }

    fn analysisAllocator(self: *Handle, fallback: std.mem.Allocator) std.mem.Allocator {
        return self.impl.analysis_arena.allocator(fallback);
    }

    pub const AssociatedBuildFile = union(enum) {
        /// The Handle has no associated build file (build.zig).
        none,
        /// The associated build file (build.zig) has not been resolved yet.
        unresolved,
        /// The associated build file (build.zig) has been successfully resolved.
        resolved: Resolved,

        pub const Resolved = struct {
            build_file: *BuildFile,
            root_source_file: []const u8,
        };

        const State = union(enum) {
            /// The initial state. The associated build file (build.zig) is resolved lazily.
            init,
            /// The associated build file (build.zig) has been requested but has not yet been resolved.
            unresolved: struct {
                /// The build files are ordered in decreasing priority.
                potential_build_files: []const *BuildFile,
                /// to avoid checking build files multiple times, a bitset stores whether or
                /// not the build file should be skipped because it has previously been
                /// found to be "unassociated" with the handle.
                has_been_checked: std.DynamicBitSetUnmanaged,
            },
            /// The Handle has no associated build file (build.zig).
            none,
            /// The associated build file (build.zig) has been successfully resolved.
            resolved: Resolved,

            fn deinit(state: *State, allocator: std.mem.Allocator) void {
                switch (state.*) {
                    .init, .none => {},
                    .unresolved => |*unresolved| {
                        allocator.free(unresolved.potential_build_files);
                        unresolved.has_been_checked.deinit(allocator);
                    },
                    .resolved => |resolved| {
                        allocator.free(resolved.root_source_file);
                    },
                }
                state.* = undefined;
            }
        };
    };

    /// Returns the associated build file (build.zig) of the handle.
    ///
    /// `DocumentStore.build_files` is guaranteed to contain this Uri.
    /// Uri memory managed by its build_file
    pub fn getAssociatedBuildFile(self: *Handle, document_store: *DocumentStore) error{ Canceled, OutOfMemory }!AssociatedBuildFile {
        comptime std.debug.assert(supports_build_system);

        try self.impl.lock.lock(document_store.io);
        defer self.impl.lock.unlock(document_store.io);

        const unresolved = switch (self.impl.associated_build_file) {
            .init => blk: {
                const potential_build_files = try document_store.collectPotentialBuildFiles(self.uri);
                errdefer document_store.allocator.free(potential_build_files);

                if (potential_build_files.len == 0) {
                    self.impl.associated_build_file = .none;
                    return .none;
                }

                var has_been_checked: std.DynamicBitSetUnmanaged = try .initEmpty(document_store.allocator, potential_build_files.len);
                errdefer has_been_checked.deinit(document_store.allocator);

                self.impl.associated_build_file = .{ .unresolved = .{
                    .has_been_checked = has_been_checked,
                    .potential_build_files = potential_build_files,
                } };

                break :blk &self.impl.associated_build_file.unresolved;
            },
            .unresolved => |*unresolved| unresolved,
            .none => return .none,
            .resolved => |resolved| return .{ .resolved = resolved },
        };

        var has_missing_build_config = false;

        var it = unresolved.has_been_checked.iterator(.{
            .kind = .unset,
            .direction = .reverse,
        });
        while (it.next()) |i| {
            const build_file = unresolved.potential_build_files[i];
            switch (try build_file.isAssociatedWith(self.uri, document_store)) {
                .unknown => {
                    has_missing_build_config = true;
                    continue;
                },
                .no => {
                    // the build file should be skipped in future calls.
                    unresolved.has_been_checked.set(i);
                    continue;
                },
                .yes => |root_source_file| {
                    // log.debug("Resolved build file of '{s}' as '{s}' root={s}", .{ self.uri.raw, build_file.uri.raw, root_source_file });
                    errdefer comptime unreachable;
                    self.impl.associated_build_file.deinit(document_store.allocator);
                    self.impl.associated_build_file = .{
                        .resolved = .{
                            .build_file = build_file,
                            .root_source_file = root_source_file,
                        },
                    };
                    return .{ .resolved = self.impl.associated_build_file.resolved };
                },
            }
        }

        if (has_missing_build_config) {
            // when build configs are missing we keep the state at .unresolved so that
            // future calls will retry until all build config are resolved.
            // Then will have a conclusive result on whether or not there is a associated build file.
            return .unresolved;
        }

        self.impl.associated_build_file.deinit(document_store.allocator);
        self.impl.associated_build_file = .none;
        return .none;
    }

    pub const GetAssociatedCompilationUnitsResult = union(enum) {
        /// The Handle has no associated compilation unit.
        none,
        /// The associated compilation unit has not been resolved yet.
        unresolved,
        /// The associated compilation unit has been successfully resolved to a list of root module.
        resolved: []const []const u8,

        fn deinit(result: *GetAssociatedCompilationUnitsResult, allocator: std.mem.Allocator) void {
            switch (result.*) {
                .none, .unresolved => {},
                .resolved => |root_source_files| {
                    allocator.free(root_source_files);
                },
            }
            result.* = undefined;
        }
    };

    /// Returns the root source file of the root module of the given handle. Same as `@import("root")`.
    pub fn getAssociatedCompilationUnits(self: *Handle, document_store: *DocumentStore) error{ Canceled, OutOfMemory }!GetAssociatedCompilationUnitsResult {
        const allocator = document_store.allocator;
        const io = document_store.io;

        const build_file, const target_root_source_file = switch (self.impl.associated_compilation_units) {
            else => return self.impl.associated_compilation_units,
            .unresolved => switch (try self.getAssociatedBuildFile(document_store)) {
                .none => return .none,
                .unresolved => return .unresolved,
                .resolved => |resolved| .{ resolved.build_file, resolved.root_source_file },
            },
        };

        const build_config = build_file.tryLockConfig(io) orelse return .none;
        defer build_file.unlockConfig(io);

        const modules = &build_config.modules.map;

        var visted: std.DynamicBitSetUnmanaged = try .initEmpty(allocator, modules.count());
        defer visted.deinit(allocator);

        var queue: std.ArrayList(usize) = try .initCapacity(allocator, 1);
        defer queue.deinit(allocator);

        const target_index = modules.getIndex(target_root_source_file).?;

        // We only care about the root source file of each root module so we convert them to a set.
        var root_modules: std.array_hash_map.String(void) = .empty;
        defer root_modules.deinit(allocator);

        try root_modules.ensureTotalCapacity(allocator, build_config.compilations.len);
        for (build_config.compilations) |compile| {
            root_modules.putAssumeCapacity(compile.root_module, {});
        }

        var results: std.ArrayList([]const u8) = .empty;
        defer results.deinit(allocator);

        // Do a graph search from root modules until we reach `root_source_file`
        for (root_modules.keys()) |root_module| {
            visted.unsetAll();
            queue.clearRetainingCapacity();
            queue.appendAssumeCapacity(modules.getIndex(root_module).?);

            while (queue.pop()) |index| {
                if (index == target_index) {
                    try results.append(allocator, root_module);
                    break;
                }

                if (visted.isSet(index)) continue;
                visted.set(index);

                const imported_modules = modules.values()[index].import_table.map.values();
                try queue.ensureUnusedCapacity(allocator, imported_modules.len);
                for (imported_modules) |root_source_file| {
                    queue.appendAssumeCapacity(modules.getIndex(root_source_file) orelse continue);
                }
            }
        }

        if (results.items.len == 0) {
            self.impl.associated_compilation_units = .none;
        } else {
            self.impl.associated_compilation_units = .{ .resolved = try results.toOwnedSlice(allocator) };
        }
        return self.impl.associated_compilation_units;
    }

    fn refresh(
        handle: *Handle,
        /// Old state will be moved into this handle to be deallocated after returning.
        old_handle: *Handle,
        /// Takes ownership.
        text: [:0]const u8,
        allocator: std.mem.Allocator,
        arena_backing_allocator: ?std.mem.Allocator,
    ) error{OutOfMemory}!void {
        const tracy_zone = tracy.traceNamed(@src(), "Handle.refresh");
        defer tracy_zone.end();

        const mode: Ast.Mode = if (std.mem.eql(u8, std.Io.Dir.path.extension(handle.uri.raw), ".zon")) .zon else .zig;
        // The unchanged prefix/suffix bounds are shared by every reuse path.
        var prefix: usize = 0;
        var old_end: usize = 0;
        var delta: i64 = 0;
        if (handle.impl.has_tree_and_source) {
            const old_source = handle.tree.source;
            const old_len = old_source.len;
            const new_len = text.len;
            const max_prefix = @min(old_len, new_len);
            prefix = commonPrefixLen(old_source, text, max_prefix);
            const suffix = commonSuffixLen(old_source, text, max_prefix - prefix);
            old_end = old_len - suffix;
            delta = @as(i64, @intCast(new_len)) - @as(i64, @intCast(old_len));
        }
        // Appending only trivia leaves the AST, token stream, imports, and
        // scope locations unchanged; reuse them instead of reparsing.
        switch (try handle.refreshTriviaOnly(old_handle, text, prefix, old_end, delta, allocator)) {
            .parsed => {
                if (handle.creation_id != 0) {
                    handle.impl.store.removeFoldingRangeTokens(handle.creation_id);
                }
            },
            .trivia => {
                // Token-based folding ranges only move with the edit.
                if (handle.creation_id != 0) {
                    handle.impl.store.appendFoldingRangeShift(
                        handle.creation_id,
                        handle.structural_generation,
                        old_end,
                        delta,
                    );
                }
                return;
            },
            .content => {
                // Token tags or text changed; analysis keyed by token index is
                // no longer valid.
                if (handle.creation_id != 0) {
                    handle.impl.store.removeFoldingRangeTokens(handle.creation_id);
                }
                handle.structural_generation +%= 1;
                return;
            },
        }
        var new_analysis_arena: AnalysisArena = blk: {
            if (arena_backing_allocator == null) {
                // Small documents do not use an arena; release a retained one.
                handle.impl.spare_analysis_arena.deinit(allocator);
                break :blk .none;
            }
            if (handle.impl.spare_analysis_arena.isActive()) {
                const spare = handle.impl.spare_analysis_arena;
                handle.impl.spare_analysis_arena = .none;
                spare.reset();
                break :blk spare;
            }
            break :blk try .init(allocator, arena_backing_allocator);
        };
        errdefer new_analysis_arena.deinit(allocator);
        const tree_allocator = new_analysis_arena.allocator(allocator);
        var new_tree = blk: {
            if (handle.impl.has_tree_and_source) {
                if (try incrementalTokens(tree_allocator, &handle.tree, text, prefix, old_end, delta)) |tokens| {
                    break :blk try parseTreeFromTokens(tree_allocator, text, mode, !new_analysis_arena.isActive(), tokens);
                }
            }
            break :blk try parseTree(tree_allocator, text, mode, !new_analysis_arena.isActive());
        };
        errdefer new_tree.deinit(tree_allocator);

        var new_file_imports: std.ArrayList(Uri) = .empty;
        errdefer {
            for (new_file_imports.items) |uri| uri.deinit(allocator);
            new_file_imports.deinit(allocator);
        }

        var new_cimports: std.MultiArrayList(CImportHandle) = .empty;
        errdefer {
            for (new_cimports.items(.source)) |source| {
                allocator.free(source);
            }
            new_cimports.deinit(allocator);
        }

        try collectImports(
            allocator,
            handle.uri,
            &new_tree,
            &new_file_imports,
            &new_cimports,
        );

        const file_imports = try finalizeImports(
            allocator,
            &new_file_imports,
            &new_cimports,
        );
        errdefer {
            for (file_imports) |uri| uri.deinit(allocator);
            allocator.free(file_imports);
        }

        // Patch the line index in place before any state is mutated: after the
        // swap the old index no longer describes `handle.tree.source`.
        if (handle.impl.has_tree_and_source) {
            try patchLineStarts(allocator, &handle.line_index, prefix, old_end, delta, text);
        }

        errdefer comptime unreachable;

        if (handle.impl.has_tree_and_source) {
            old_handle.tree = handle.tree;
            old_handle.impl.has_tree_and_source = true;
            // Non-owning: the chunks become the next edit's spare arena, but
            // the retired tree must not be deinitialized inside them.
            old_handle.impl.analysis_arena = handle.impl.analysis_arena.borrow();
        }
        old_handle.cimports = handle.cimports;

        handle.tree = new_tree;
        handle.structural_generation +%= 1;
        old_handle.file_imports = handle.file_imports;
        handle.file_imports = file_imports;
        handle.cimports = new_cimports;
        handle.impl.has_tree_and_source = true;
        if (handle.impl.analysis_arena.isActive() and handle.impl.analysis_arena.owned) {
            handle.impl.spare_analysis_arena = handle.impl.analysis_arena;
        }
        handle.impl.analysis_arena = new_analysis_arena;

        old_handle.document_scope = handle.document_scope;
        handle.document_scope = .unset;
        handle.document_scope_cached.store(null, .monotonic);
        handle.source_hash.value = null;
        old_handle.trigram_store = handle.trigram_store;
        handle.trigram_store = .unset;
    }

    const Reuse = enum {
        /// The edit needs a full parse.
        parsed,
        /// Only trivia changed; token tags, text, and scope structure are
        /// unchanged.
        trivia,
        /// The tree was reused but token tags or token text changed.
        content,
    };

    /// Handles an edit that stays inside one trivia gap (whitespace or a
    /// non-doc comment) by reusing the parsed tree and the built document
    /// scope. Returns `.parsed` when the caller must parse the source.
    fn refreshTriviaOnly(
        handle: *Handle,
        old_handle: *Handle,
        text: [:0]const u8,
        prefix: usize,
        old_end: usize,
        delta: i64,
        allocator: std.mem.Allocator,
    ) error{OutOfMemory}!Reuse {
        if (!handle.impl.has_tree_and_source) return .parsed;
        const old_tree = &handle.tree;
        const old_source = old_tree.source;
        if (old_tree.errors.len != 0) return .parsed;
        if (old_tree.tokens.len == 0) return .parsed;

        const new_len = text.len;
        var shift_from: usize = undefined;
        var recollect_imports = false;
        var rebuild_lookup = false;
        var structural_change = false;
        var swap_tag: ?KeywordSwap = null;
        if (triviaGapEdit(old_tree, prefix, old_end, text, new_len, delta)) |from| {
            shift_from = from;
        } else if (keywordSwapEdit(old_tree, prefix, old_end, text, delta)) |edited| {
            structural_change = true;
            swap_tag = edited;
            shift_from = edited.token + 1;
        } else if (tokenContentEdit(old_tree, prefix, old_end, text, delta)) |token| {
            structural_change = true;
            if (old_tree.tokenTag(token) == .identifier) {
                if (handle.document_scope.value) |*scope| {
                    const is_declaration = scope.hasDeclarationName(
                        old_tree,
                        token,
                        handle.analysisAllocator(allocator),
                    ) catch scopeHasDeclarationName(scope, old_tree, token);
                    rebuild_lookup = is_declaration;
                }
            }
            shift_from = token + 1;
            switch (old_tree.tokenTag(token)) {
                .string_literal, .multiline_string_literal_line => recollect_imports = true,
                else => {},
            }
        } else {
            return .parsed;
        }

        var new_imports: ?[]Uri = null;
        var new_cimports: std.MultiArrayList(CImportHandle) = .empty;
        if (recollect_imports) {
            var file_imports_list: std.ArrayList(Uri) = .empty;
            errdefer {
                for (file_imports_list.items) |uri| uri.deinit(allocator);
                file_imports_list.deinit(allocator);
            }
            errdefer {
                for (new_cimports.items(.source)) |source| allocator.free(source);
                new_cimports.deinit(allocator);
            }
            var import_tree = old_tree.*;
            import_tree.source = text;
            try collectImports(allocator, handle.uri, &import_tree, &file_imports_list, &new_cimports);
            new_imports = try finalizeImports(allocator, &file_imports_list, &new_cimports);
            errdefer if (new_imports) |imports| {
                for (imports) |uri| uri.deinit(allocator);
                allocator.free(imports);
                for (new_cimports.items(.source)) |source| allocator.free(source);
                new_cimports.deinit(allocator);
            };
        }

        try patchLineStarts(allocator, &handle.line_index, prefix, old_end, delta, text);

        var new_tree = old_tree.*;
        new_tree.source = text;
        if (swap_tag) |edited| new_tree.tokens.items(.tag)[edited.token] = edited.tag;
        // Every token at or after the edit moves with the source bytes.
        for (new_tree.tokens.items(.start)[shift_from..]) |*start| {
            start.* = @intCast(@as(i64, start.*) + delta);
        }

        // The old handle keeps only the retired source buffer; the token,
        // node, and extra arrays move to the new tree.
        old_handle.tree = .{
            .source = old_source,
            .mode = old_tree.mode,
            .tokens = .empty,
            .nodes = .empty,
            .extra_data = &.{},
            .errors = &.{},
        };
        old_handle.impl.has_tree_and_source = true;
        old_handle.impl.analysis_arena = handle.impl.analysis_arena.borrow();
        if (new_imports) |imports| {
            old_handle.file_imports = handle.file_imports;
            old_handle.cimports = handle.cimports;
            handle.file_imports = imports;
            handle.cimports = new_cimports;
        } else {
            old_handle.file_imports = &.{};
            old_handle.cimports = .empty;
        }
        old_handle.document_scope = .unset;
        old_handle.document_scope_cached.store(null, .monotonic);
        old_handle.trigram_store = handle.trigram_store;
        handle.trigram_store = .unset;

        handle.tree = new_tree;
        handle.source_hash.value = null;

        // The scope borrowed the old source; point it at the new buffer and
        // move every location after the edit.
        if (handle.document_scope.value) |*scope| {
            scope.source = text;
            scope.shiftLocationsAfter(old_end, delta);
            if (rebuild_lookup) scope.rebuildDeclarationLookup();
        }
        return if (structural_change) .content else .trivia;
    }

    /// Returns whether `token` is the name token of a scope declaration.
    /// Renaming a declaration changes the lookup map, so those edits parse.
    fn scopeHasDeclarationName(scope: *const DocumentScope, tree: *const Ast, token: Ast.TokenIndex) bool {
        for (0..scope.declarations.len) |index| {
            if (scope.declarations.get(index).nameToken(tree) == token) return true;
        }
        return false;
    }

    /// Returns the first token to shift when the edit stays inside one gap
    /// between tokens, or null when the gap check fails.
    fn triviaGapEdit(
        tree: *const Ast,
        prefix: usize,
        old_end: usize,
        text: [:0]const u8,
        new_len: usize,
        delta: i64,
    ) ?usize {
        const start_gap = triviaGap(tree, prefix) orelse return null;
        const end_gap = triviaGap(tree, old_end) orelse return null;
        if (!std.meta.eql(start_gap, end_gap)) return null;
        // The new gap must reach the same right token (or EOF) at its shifted
        // position; otherwise the edit created or swallowed tokens.
        const left_end = if (start_gap.left) |left| offsets.tokenToLoc(tree, left).end else 0;
        if (left_end > prefix) return null;
        var tokenizer: std.zig.Tokenizer = .init(text);
        tokenizer.index = left_end;
        const first = tokenizer.next();
        if (start_gap.right) |right| {
            const right_start = @as(i64, @intCast(tree.tokenStart(right))) + delta;
            if (right_start < 0 or first.tag != tree.tokenTag(right) or
                first.loc.start != @as(usize, @intCast(right_start))) return null;
        } else {
            if (first.tag != .eof or first.loc.start != new_len) return null;
        }
        return start_gap.right orelse tree.tokens.len - 1;
    }

    /// Returns the token that contains `index` or touches it at an edge.
    /// At a token boundary `prefer_left` selects the token before the index.
    fn tokenAt(tree: *const Ast, index: usize, prefer_left: bool) ?Ast.TokenIndex {
        return switch (offsets.sourceIndexToTokenIndex(tree, index)) {
            .one => |token| token,
            .between => |gap| blk: {
                if (prefer_left and offsets.tokenToLoc(tree, gap.left).end == index) break :blk gap.left;
                if (tree.tokenStart(gap.right) == index) break :blk gap.right;
                if (offsets.tokenToLoc(tree, gap.left).end == index) break :blk gap.left;
                break :blk null;
            },
            .none => null,
        };
    }

    /// Returns the edited token and its new tag when the edit replaces a
    /// `const`/`var` keyword. Those keywords are a var declaration's mut token;
    /// the AST node tags do not depend on which one is present.
    fn keywordSwapEdit(
        tree: *const Ast,
        prefix: usize,
        old_end: usize,
        text: [:0]const u8,
        delta: i64,
    ) ?KeywordSwap {
        const token = tokenAt(tree, prefix, false) orelse return null;
        const end_token = tokenAt(tree, old_end, true) orelse return null;
        if (token != end_token) return null;
        switch (tree.tokenTag(token)) {
            .keyword_const, .keyword_var => {},
            else => return null,
        }
        const start = tree.tokenStart(token);
        if (start != prefix) return null;
        const old_token_end = offsets.tokenToLoc(tree, token).end;
        if (old_token_end != old_end) return null;
        var tokenizer: std.zig.Tokenizer = .init(text);
        tokenizer.index = start;
        const edited = tokenizer.next();
        switch (edited.tag) {
            .keyword_const, .keyword_var => {},
            else => return null,
        }
        if (edited.loc.start != start) return null;
        const new_token_end = @as(i64, @intCast(old_token_end)) + delta;
        if (new_token_end < 0 or edited.loc.end != @as(usize, @intCast(new_token_end))) return null;
        const next_token = token + 1;
        if (next_token >= tree.tokens.len) return null;
        const next = tokenizer.next();
        const next_start = @as(i64, @intCast(tree.tokenStart(next_token))) + delta;
        if (next_start < 0 or next.tag != tree.tokenTag(next_token) or
            next.loc.start != @as(usize, @intCast(next_start))) return null;
        return .{ .token = token, .tag = edited.tag };
    }

    /// Returns the token containing the changed region when the edit only
    /// changes that token's content and keeps its tag, start, and shifted end,
    /// or null when the token stream may have changed.
    fn tokenContentEdit(
        tree: *const Ast,
        prefix: usize,
        old_end: usize,
        text: [:0]const u8,
        delta: i64,
    ) ?Ast.TokenIndex {
        // An empty region is an insertion at a token boundary; only extending
        // the token before it can keep the token start unchanged.
        const token = tokenAt(tree, prefix, prefix == old_end) orelse return null;
        const end_token = tokenAt(tree, old_end, true) orelse return null;
        if (token != end_token) return null;
        switch (tree.tokenTag(token)) {
            .identifier,
            .string_literal,
            .multiline_string_literal_line,
            .char_literal,
            .number_literal,
            .doc_comment,
            .container_doc_comment,
            => {},
            else => return null,
        }
        const start = tree.tokenStart(token);
        const old_token_end = offsets.tokenToLoc(tree, token).end;
        // The edit must stay strictly inside the token so its tag and start
        // cannot change.
        if (start >= prefix or old_end > old_token_end) return null;
        const new_token_end = @as(i64, @intCast(old_token_end)) + delta;
        if (new_token_end < 0) return null;
        var tokenizer: std.zig.Tokenizer = .init(text);
        tokenizer.index = start;
        const edited = tokenizer.next();
        if (edited.tag != tree.tokenTag(token) or
            edited.loc.end != @as(usize, @intCast(new_token_end))) return null;
        // The next token must still follow at its shifted position.
        const next_token = token + 1;
        if (next_token >= tree.tokens.len) return null;
        const next = tokenizer.next();
        const next_start = @as(i64, @intCast(tree.tokenStart(next_token))) + delta;
        if (next_start < 0 or next.tag != tree.tokenTag(next_token) or
            next.loc.start != @as(usize, @intCast(next_start))) return null;
        return token;
    }

    fn commonPrefixLen(a: []const u8, b: []const u8, max: usize) usize {
        const Vec = @Vector(16, u8);
        var i: usize = 0;
        while (i + 16 <= max) : (i += 16) {
            const va: Vec = a[i..][0..16].*;
            const vb: Vec = b[i..][0..16].*;
            if (!@reduce(.And, va == vb)) break;
        }
        while (i < max and a[i] == b[i]) : (i += 1) {}
        return i;
    }

    fn commonSuffixLen(a: []const u8, b: []const u8, max: usize) usize {
        const Vec = @Vector(16, u8);
        var i: usize = 0;
        while (i + 16 <= max) : (i += 16) {
            const va: Vec = a[a.len - i - 16 ..][0..16].*;
            const vb: Vec = b[b.len - i - 16 ..][0..16].*;
            if (!@reduce(.And, va == vb)) break;
        }
        while (i < max and a[a.len - 1 - i] == b[b.len - 1 - i]) : (i += 1) {}
        return i;
    }

    const TriviaGap = struct {
        left: ?Ast.TokenIndex,
        right: ?Ast.TokenIndex,
    };

    const KeywordSwap = struct {
        token: Ast.TokenIndex,
        tag: std.zig.Token.Tag,
    };

    /// Returns the gap between two tokens that contains `index`, or null when
    /// the index is inside a token. A token edge counts as the gap next to it.
    fn triviaGap(tree: *const Ast, index: usize) ?TriviaGap {
        return switch (offsets.sourceIndexToTokenIndex(tree, index)) {
            .none => |gap| .{ .left = gap.left, .right = gap.right },
            .between => |gap| .{ .left = gap.left, .right = gap.right },
            .one => |token| blk: {
                if (tree.tokenStart(token) == index) {
                    break :blk .{
                        .left = if (token == 0) null else token - 1,
                        .right = if (tree.tokenTag(token) == .eof) null else token,
                    };
                }
                if (offsets.tokenToLoc(tree, token).end == index) {
                    const next: ?Ast.TokenIndex = if (token + 1 < tree.tokens.len) token + 1 else null;
                    break :blk .{
                        .left = token,
                        .right = if (next) |n| if (tree.tokenTag(n) == .eof) null else n else null,
                    };
                }
                break :blk null;
            },
        };
    }

    fn finalizeImports(
        allocator: std.mem.Allocator,
        file_imports: *std.ArrayList(Uri),
        cimports: *std.MultiArrayList(CImportHandle),
    ) error{OutOfMemory}![]Uri {
        if (cimports.capacity != cimports.len) {
            try cimports.setCapacity(allocator, cimports.len);
        }
        return try file_imports.toOwnedSlice(allocator);
    }

    fn parseTree(
        allocator: std.mem.Allocator,
        new_text: [:0]const u8,
        mode: Ast.Mode,
        compact: bool,
    ) error{OutOfMemory}!Ast {
        const tracy_zone = tracy.traceNamed(@src(), "Ast.parse");
        defer tracy_zone.end();

        // Tokenize into a raw allocation: every token slot is written before
        // it is read, so the safe-mode poison fill of the token buffer (about
        // one eighth of the source size) is pure overhead on every edit.
        var tokens: Ast.TokenList = .empty;
        errdefer if (tokens.capacity != 0) tokens.deinit(allocator);
        try multi_array_list.ensureTotalCapacityUnpoisoned(allocator, &tokens, new_text.len / 8 + 1);
        var tokenizer: std.zig.Tokenizer = .init(new_text);
        while (true) {
            const token = tokenizer.next();
            if (tokens.len == tokens.capacity)
                try multi_array_list.ensureTotalCapacityUnpoisoned(allocator, &tokens, tokens.len + 1);
            tokens.appendAssumeCapacity(.{
                .tag = token.tag,
                .start = @intCast(token.loc.start),
            });
            if (token.tag == .eof) break;
        }
        const token_slice = tokens.slice();
        tokens = .empty;
        return parseTreeFromTokens(allocator, new_text, mode, compact, token_slice);
    }

    fn parseTreeFromTokens(
        allocator: std.mem.Allocator,
        new_text: [:0]const u8,
        mode: Ast.Mode,
        compact: bool,
        token_slice: Ast.TokenList.Slice,
    ) error{OutOfMemory}!Ast {
        // On success the tree owns the token slice, so it is only freed here
        // when parsing itself fails; a later errdefer would double free it
        // after `tree.deinit`.
        var owned_tokens = token_slice;
        var tree = Ast.parseTokens(allocator, new_text, owned_tokens, mode) catch |err| {
            owned_tokens.deinit(allocator);
            return err;
        };
        errdefer tree.deinit(allocator);
        // Arena frees are bulk operations. Compacting would allocate a second
        // copy while retaining the original allocation until the arena dies.
        if (!compact) return tree;

        // remove unused capacity
        var nodes = tree.nodes.toMultiArrayList();
        try multi_array_list.shrinkAndFree(allocator, &nodes);
        tree.nodes = nodes.slice();

        // remove unused capacity
        var tokens_list = tree.tokens.toMultiArrayList();
        try multi_array_list.shrinkAndFree(allocator, &tokens_list);
        tree.tokens = tokens_list.slice();
        return tree;
    }

    /// Re-tokenizes only the changed region and splices the unchanged prefix
    /// and suffix of the previous token stream. Returns null when the streams
    /// cannot be resynchronized and the caller must tokenize everything.
    fn incrementalTokens(
        allocator: std.mem.Allocator,
        old_tree: *const Ast,
        text: [:0]const u8,
        prefix: usize,
        old_end: usize,
        delta: i64,
    ) error{OutOfMemory}!?Ast.TokenList.Slice {
        if (old_tree.tokens.len == 0) return null;
        // A recovered parse may contain an incomplete token boundary. Start
        // from the complete source so fixing an error cannot retain it.
        if (old_tree.errors.len != 0) return null;
        const eof_index = old_tree.tokens.len - 1;

        // Find the token before the edit, then re-lex it too: inserting at
        // its end may extend an identifier into a keyword or join operators.
        var prefix_count: usize = 0;
        var tokenize_from: usize = 0;
        var low: usize = 0;
        var high: usize = eof_index;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (offsets.tokenToLoc(old_tree, @intCast(middle)).end <= prefix) {
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        if (low != 0) {
            prefix_count = low - 1;
            tokenize_from = old_tree.tokenStart(@intCast(low - 1));
        }

        // First token (including EOF) at or after the old change end.
        low = 0;
        high = old_tree.tokens.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (old_tree.tokenStart(@intCast(middle)) < old_end) {
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        if (low >= old_tree.tokens.len) return null;
        const suffix_old: usize = low;
        if (suffix_old < prefix_count) return null;
        const suffix_new_start_i = @as(i64, @intCast(old_tree.tokenStart(@intCast(suffix_old)))) + delta;
        if (suffix_new_start_i < 0) return null;
        const suffix_new_start: usize = @intCast(suffix_new_start_i);

        var list: Ast.TokenList = .empty;
        errdefer if (list.capacity != 0) list.deinit(allocator);
        try multi_array_list.ensureTotalCapacityUnpoisoned(allocator, &list, old_tree.tokens.len + 8);
        for (0..prefix_count) |index| list.appendAssumeCapacity(old_tree.tokens.get(@intCast(index)));

        var tokenizer: std.zig.Tokenizer = .init(text);
        tokenizer.index = tokenize_from;
        var matched = false;
        while (true) {
            const token = tokenizer.next();
            if (token.loc.start >= suffix_new_start) {
                if (token.tag == old_tree.tokenTag(@intCast(suffix_old)) and token.loc.start == suffix_new_start) {
                    matched = true;
                }
                break;
            }
            if (token.tag == .eof) break;
            if (list.len == list.capacity)
                try multi_array_list.ensureTotalCapacityUnpoisoned(allocator, &list, list.len + 1);
            list.appendAssumeCapacity(.{ .tag = token.tag, .start = @intCast(token.loc.start) });
        }
        if (!matched) {
            list.deinit(allocator);
            return null;
        }
        for (suffix_old..old_tree.tokens.len) |index| {
            const token = old_tree.tokens.get(@intCast(index));
            if (list.len == list.capacity)
                try multi_array_list.ensureTotalCapacityUnpoisoned(allocator, &list, list.len + 1);
            list.appendAssumeCapacity(.{
                .tag = token.tag,
                .start = @intCast(@as(i64, @intCast(token.start)) + delta),
            });
        }
        return list.toOwnedSlice();
    }

    fn collectImports(
        allocator: std.mem.Allocator,
        uri: Uri,
        tree: *const Ast,
        file_imports: *std.ArrayList(Uri),
        cimports: *std.MultiArrayList(CImportHandle),
    ) error{OutOfMemory}!void {
        const tracy_zone = tracy.trace(@src());
        defer tracy_zone.end();

        var parsed_uri: ?std.Uri = null;

        const node_tags = tree.nodes.items(.tag);
        for (node_tags, 0..) |tag, i| {
            const node: Ast.Node.Index = @enumFromInt(i);

            switch (tag) {
                .builtin_call,
                .builtin_call_comma,
                .builtin_call_two,
                .builtin_call_two_comma,
                => {},
                else => continue,
            }
            const builtin_kind = importBuiltinKind(
                tree.source,
                tree.tokenStart(tree.nodeMainToken(node)),
            );

            if (builtin_kind == .import) {
                var buffer: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, node).?;
                if (params.len < 1) continue;
                if (tree.nodeTag(params[0]) != .string_literal) continue;

                var import_string = offsets.tokenToSlice(tree, tree.nodeMainToken(params[0]));
                import_string = import_string[1 .. import_string.len - 1];

                if (!std.mem.endsWith(u8, import_string, ".zig")) continue;

                try file_imports.ensureUnusedCapacity(allocator, 1);
                const base_uri = parsed_uri orelse blk: {
                    parsed_uri = uri.toStdUri();
                    break :blk parsed_uri.?;
                };
                const import_uri = try Uri.resolveImport(allocator, uri, base_uri, import_string);
                file_imports.appendAssumeCapacity(import_uri);
                continue;
            }

            if (builtin_kind == .c_import) {
                const c_source = translate_c.convertCInclude(allocator, tree, node) catch |err| switch (err) {
                    error.Unsupported => continue,
                    error.OutOfMemory => return error.OutOfMemory,
                };
                errdefer allocator.free(c_source);

                try cimports.ensureUnusedCapacity(allocator, 1);

                var hasher: CImportHasher = .init(&@splat(0));
                hasher.update(c_source);

                cimports.appendAssumeCapacity(.{
                    .node = node,
                    .hash = hasher.finalResult(),
                    .source = c_source,
                });
                continue;
            }
        }
    }

    const ImportBuiltinKind = enum { other, import, c_import };

    fn importBuiltinKind(source: [:0]const u8, start: Ast.ByteOffset) ImportBuiltinKind {
        if (matchesBuiltinName(source, start, "@import")) return .import;
        if (matchesBuiltinName(source, start, "@cImport")) return .c_import;
        return .other;
    }

    fn matchesBuiltinName(source: [:0]const u8, start: Ast.ByteOffset, comptime name: []const u8) bool {
        const remaining = source[start..];
        return std.mem.startsWith(u8, remaining, name) and
            !offsets.isSymbolChar(remaining[name.len]);
    }

    /// Releases a parsed tree without the safe-mode poison pass that
    /// `Allocator.free` would run over every buffer before the allocator
    /// reuses it.
    fn deinitTreeUnpoisoned(tree: *Ast, allocator: std.mem.Allocator) void {
        multi_array_list.deinitSliceUnpoisoned(allocator, &tree.tokens);
        multi_array_list.deinitSliceUnpoisoned(allocator, &tree.nodes);
        if (tree.extra_data.len != 0) {
            allocator.rawFree(std.mem.sliceAsBytes(tree.extra_data), .fromByteUnits(@alignOf(u32)), @returnAddress());
        }
        if (tree.errors.len != 0) {
            allocator.rawFree(@constCast(std.mem.sliceAsBytes(tree.errors)), .fromByteUnits(@alignOf(Ast.Error)), @returnAddress());
        }
        tree.* = undefined;
    }

    /// A handle that can only be deallocated. Keep in sync with `deinit`.
    const dead: Handle = .{
        .uri = undefined,
        .tree = undefined,
        .file_imports = &.{},
        .cimports = .empty,
        .lsp_synced = undefined,
        .impl = .{
            .store = undefined,
            .has_tree_and_source = false,
            .analysis_arena = .none,
        },
    };

    /// Caller must free `Handle.uri` if needed.
    /// Keep in sync with `dead`.
    fn deinit(self: *Handle, allocator: std.mem.Allocator) void {
        const tracy_zone = tracy.trace(@src());
        defer tracy_zone.end();

        const analysis_allocator = self.analysisAllocator(allocator);
        // With an active arena every derived structure lives in it, and the
        // arena's bulk deinit reclaims that memory. Freeing each list first
        // would only add the safe-mode poison pass over the same bytes.
        const arena_owns_analysis = self.impl.analysis_arena.isActive();
        if (!arena_owns_analysis) {
            self.document_scope.deinit(analysis_allocator);
            self.trigram_store.deinit(analysis_allocator);
        }
        self.line_index.deinit(allocator);
        if (self.impl.has_tree_and_source) {
            // The whole document is about to be released; skip the safe-mode
            // poison pass that `free` would run over its bytes.
            allocator.rawFree(
                @constCast(self.tree.source.ptr[0 .. self.tree.source.len + 1]),
                .of(u8),
                @returnAddress(),
            );
            if (!arena_owns_analysis) deinitTreeUnpoisoned(&self.tree, analysis_allocator);
        }
        self.impl.analysis_arena.deinit(allocator);
        self.impl.spare_analysis_arena.deinit(allocator);
        for (self.file_imports) |uri| uri.deinit(allocator);
        allocator.free(self.file_imports);

        for (self.cimports.items(.source)) |source| allocator.free(source);
        self.cimports.deinit(allocator);

        self.impl.associated_build_file.deinit(allocator);
        self.impl.associated_compilation_units.deinit(allocator);

        self.* = undefined;
    }

    const Future = struct {
        event: std.Io.Event,
        handle: Handle,
        err: ?ReadFileError,

        pub fn await(f: *Future, io: std.Io) ReadFileError!*Handle {
            try f.event.wait(io);
            return f.err orelse return &f.handle;
        }
    };

    fn Lazy(comptime T: type, comptime Context: type) type {
        return struct {
            mutex: std.Io.Mutex,
            value: ?T,

            const LazyResource = @This();

            pub const unset: LazyResource = .{
                .mutex = .init,
                .value = null,
            };

            pub fn deinit(lazy: *LazyResource, allocator: std.mem.Allocator) void {
                const value: *T = if (lazy.value) |*value| value else return;
                Context.deinit(value, allocator);
                lazy.value = undefined;
            }

            pub fn get(lazy: *LazyResource, handle: *Handle) error{OutOfMemory}!*const T {
                const tracy_zone = tracy.traceNamed(@src(), "Lazy(" ++ @typeName(T) ++ ").get");
                defer tracy_zone.end();

                const store = handle.impl.store;
                const io = store.io;

                lazy.mutex.lockUncancelable(io);
                defer lazy.mutex.unlock(io);
                if (lazy.value == null) {
                    lazy.value = try Context.create(handle, handle.analysisAllocator(store.allocator));
                }
                return &lazy.value.?;
            }

            pub fn getOrNull(lazy: *LazyResource, handle: *Handle) ?*const T {
                const tracy_zone = tracy.traceNamed(@src(), "Lazy(" ++ @typeName(T) ++ ").getOrNull");
                defer tracy_zone.end();

                const store = handle.impl.store;
                const io = store.io;
                handle.impl.lock.lockUncancelable(io);
                defer handle.impl.lock.unlock(io);
                return if (lazy.value) |*value| value else null;
            }

            pub fn getCached(lazy: *LazyResource) *const T {
                return &lazy.value.?;
            }
        };
    }

    pub const DocumentScopeLazy = Lazy(DocumentScope, DocumentStoreContext);

    const DocumentStoreContext = struct {
        const ScopeCapacities = struct {
            declarations: usize,
            scopes: usize,
        };

        fn capacities(tree: *const Ast) ScopeCapacities {
            return capacitiesFromTags(tree.nodes.items(.tag));
        }

        fn capacitiesFromTags(tags: []const Ast.Node.Tag) ScopeCapacities {
            const baseline = if (tags.len < 256) 0 else tags.len / 24 + 32;
            if (tags.len < 1024) return .{ .declarations = baseline, .scopes = baseline / 2 };

            // A bounded sample catches generated sources and platform constant
            // tables whose declaration density is far above the usual ratio,
            // and counts the scope-creating tags so block-heavy files do not
            // grow the scope list after every edit.
            const sample_count = 64;
            var declaration_tags: usize = 0;
            var scope_tags: usize = 0;
            for (0..sample_count) |sample_index| {
                const index: usize = @intCast(
                    (@as(u64, @intCast(sample_index)) * @as(u64, @intCast(tags.len))) / sample_count,
                );
                switch (tags[index]) {
                    .global_var_decl,
                    .local_var_decl,
                    .simple_var_decl,
                    .aligned_var_decl,
                    .fn_proto,
                    .fn_proto_multi,
                    .fn_proto_one,
                    .fn_proto_simple,
                    .fn_decl,
                    .container_field,
                    .container_field_init,
                    .container_field_align,
                    => declaration_tags += 1,
                    else => {},
                }
                switch (tags[index]) {
                    .block,
                    .block_semicolon,
                    .block_two,
                    .block_two_semicolon,
                    .fn_proto,
                    .fn_proto_multi,
                    .fn_proto_one,
                    .fn_proto_simple,
                    .fn_decl,
                    .container_decl,
                    .container_decl_trailing,
                    .container_decl_arg,
                    .container_decl_arg_trailing,
                    .container_decl_two,
                    .container_decl_two_trailing,
                    .tagged_union,
                    .tagged_union_trailing,
                    .tagged_union_two,
                    .tagged_union_two_trailing,
                    .tagged_union_enum_tag,
                    .tagged_union_enum_tag_trailing,
                    .@"if",
                    .if_simple,
                    .@"while",
                    .while_simple,
                    .while_cont,
                    .@"for",
                    .for_simple,
                    .@"catch",
                    .@"switch",
                    .switch_comma,
                    .switch_case,
                    .switch_case_one,
                    .switch_case_inline,
                    .switch_case_inline_one,
                    => scope_tags += 1,
                    else => {},
                }
            }
            var declarations = baseline;
            if (declaration_tags > sample_count / 8) {
                const sampled_estimate: usize = @intCast(
                    (@as(u64, @intCast(declaration_tags)) * @as(u64, @intCast(tags.len))) / sample_count + 32,
                );
                declarations = @max(baseline, sampled_estimate);
            }
            const sampled_scopes: usize = @intCast(
                (@as(u64, @intCast(scope_tags)) * @as(u64, @intCast(tags.len))) / sample_count + 32,
            );
            // Keep the historical half-declaration floor so ordinary files
            // reserve no more than before.
            const scopes = @max(declarations / 2, sampled_scopes);
            return .{ .declarations = declarations, .scopes = scopes };
        }

        fn create(handle: *Handle, allocator: std.mem.Allocator) error{OutOfMemory}!DocumentScope {
            // Pre-sizing the coupled declaration containers avoids repeated growth
            // before they are compacted by shrinkToFit below. Keep small ASTs on
            // the lazy allocation path to avoid adding work for tiny documents.
            const capacity = capacities(&handle.tree);
            var document_scope: DocumentScope = try .initWithCapacities(
                allocator,
                &handle.tree,
                capacity.declarations,
                capacity.scopes,
            );
            errdefer document_scope.deinit(allocator);

            // With an active arena the over-allocation dies with the arena, and
            // compacting would only copy data between retained chunks.
            if (!handle.impl.analysis_arena.isActive()) {
                try document_scope.shrinkToFit(allocator);
            }

            return document_scope;
        }
        fn deinit(document_scope: *DocumentScope, allocator: std.mem.Allocator) void {
            document_scope.deinit(allocator);
        }
    };

    const TrigramStoreContext = struct {
        fn create(handle: *Handle, allocator: std.mem.Allocator) error{OutOfMemory}!TrigramStore {
            const capacity_hint = if (handle.impl.analysis_arena.isActive())
                handle.tree.rootDecls().len
            else
                0;
            return try .initWithDeclarationCapacity(allocator, &handle.tree, capacity_hint);
        }
        fn deinit(trigram_store: *TrigramStore, allocator: std.mem.Allocator) void {
            trigram_store.deinit(allocator);
        }
    };
};

pub const HandleIterator = struct {
    store: *DocumentStore,
    i: usize = 0,
    initial_count: usize = undefined,

    pub fn next(it: *HandleIterator) ?*Handle {
        while (true) {
            const future = future: {
                it.store.mutex.lockUncancelable(it.store.io);
                defer it.store.mutex.unlock(it.store.io);
                const handle_count = it.store.handles.count();
                if (it.i == 0) it.initial_count = handle_count;
                switch (std.math.order(it.i, handle_count)) {
                    .lt => {},
                    .eq => return null,
                    .gt => unreachable, // handle count decreased
                }
                break :future it.store.handles.values()[it.i];
            };
            it.i += 1;
            // Loading a handle invalidates caches under the store mutex.
            // Let that loader finish before awaiting its future.
            return future.await(it.store.io) catch continue;
        }
    }
};

pub const ErrorMessage = struct {
    loc: offsets.Loc,
    code: []const u8,
    message: []const u8,
};

pub fn deinit(self: *DocumentStore) void {
    if (supports_build_system) {
        self.wait_group.cancel(self.io);
    }
    self.clearStringListCacheLocked();
    self.string_list_cache.deinit(self.allocator);
    self.clearStructAttributeCacheLocked();
    self.struct_attribute_cache.deinit(self.allocator);
    self.clearTupleTypeCacheLocked();
    self.tuple_type_cache.deinit(self.allocator);
    self.clearUnionAlignmentCacheLocked();
    self.union_alignment_cache.deinit(self.allocator);
    self.clearGeneratedFieldCacheLocked();
    self.generated_field_cache.deinit(self.allocator);
    self.clearGeneratedDetailCacheLocked();
    self.clearSemanticTokensCacheLocked();
    self.semantic_tokens_cache.deinit(self.allocator);
    self.clearDocumentSymbolsCacheLocked();
    self.document_symbols_cache.deinit(self.allocator);
    self.clearFoldingRangesCacheLocked();
    self.folding_ranges_cache.deinit(self.allocator);
    self.clearInlayHintsCacheLocked();
    self.inlay_hints_cache.deinit(self.allocator);
    self.clearSemanticTokensRangeCacheLocked();
    self.semantic_tokens_range_cache.deinit(self.allocator);
    self.clearHighlightCacheLocked();
    self.highlight_cache.deinit(self.allocator);
    self.clearReferencesCacheLocked();
    self.references_cache.deinit(self.allocator);
    self.clearTokenClassificationsLocked();
    self.token_classifications.deinit(self.allocator);
    self.clearInlayHintTokensLocked();
    self.inlay_hint_tokens.deinit(self.allocator);
    self.clearDocumentSymbolTokensLocked();
    self.document_symbol_tokens.deinit(self.allocator);
    self.clearHighlightTokensLocked();
    self.highlight_tokens.deinit(self.allocator);
    self.clearFoldingRangeTokensLocked();
    self.folding_range_tokens.deinit(self.allocator);
    self.generated_detail_cache.deinit(self.allocator);
    self.union_safety_cache.deinit(self.allocator);
    self.type_function_result_cache.deinit(self.allocator);
    self.field_access_type_cache.deinit(self.allocator);
    self.needs_evaluation_cache.deinit(self.allocator);

    for (self.handles.keys(), self.handles.values()) |uri, future| {
        if (future.await(self.io)) |handle| handle.deinit(self.allocator) else |_| {}
        uri.deinit(self.allocator);
        self.allocator.destroy(future);
    }
    self.handles.deinit(self.allocator);

    if (supports_build_system) {
        for (self.build_files.values()) |build_file| {
            build_file.deinit(self.allocator);
            self.allocator.destroy(build_file);
        }
        self.build_files.deinit(self.allocator);

        for (self.cimports.values()) |*result| {
            result.deinit(self.allocator);
        }
        self.cimports.deinit(self.allocator);
    }

    self.* = undefined;
}

/// Returns a handle to the given document
/// **Thread safe** takes a shared lock
/// This function does not protect against data races from modifying the Handle
pub fn getCachedStringList(self: *DocumentStore, key: StringListCacheKey) ?CachedStringList {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.string_list_cache.get(key);
}

/// Cache a resolved wide name list. The store owns the two arrays.
pub fn putCachedStringList(self: *DocumentStore, key: StringListCacheKey, value: CachedStringList) std.mem.Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.string_list_cache.count() >= string_list_cache_limit) self.clearStringListCacheLocked();
    const gop = try self.string_list_cache.getOrPut(self.allocator, key);
    if (gop.found_existing) {
        self.allocator.free(gop.value_ptr.names);
        self.allocator.free(gop.value_ptr.interned);
    }
    gop.value_ptr.* = value;
}

fn clearStringListCacheLocked(self: *DocumentStore) void {
    var it = self.string_list_cache.valueIterator();
    while (it.next()) |value| {
        self.allocator.free(value.names);
        self.allocator.free(value.interned);
    }
    self.string_list_cache.clearRetainingCapacity();
}

pub fn getCachedStructAttributes(self: *DocumentStore, key: StringListCacheKey) ?CachedStructAttributes {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.struct_attribute_cache.get(key);
}

/// Cache zeroed attribute arrays for a wide all-empty attribute list.
pub fn putCachedStructAttributes(self: *DocumentStore, key: StringListCacheKey, value: CachedStructAttributes) std.mem.Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.struct_attribute_cache.count() >= string_list_cache_limit) self.clearStructAttributeCacheLocked();
    const gop = try self.struct_attribute_cache.getOrPut(self.allocator, key);
    if (gop.found_existing) {
        self.allocator.free(gop.value_ptr.alignments);
        self.allocator.free(gop.value_ptr.comptime_fields);
    }
    gop.value_ptr.* = value;
}

fn clearStructAttributeCacheLocked(self: *DocumentStore) void {
    var it = self.struct_attribute_cache.valueIterator();
    while (it.next()) |value| {
        self.allocator.free(value.alignments);
        self.allocator.free(value.comptime_fields);
    }
    self.struct_attribute_cache.clearRetainingCapacity();
}

pub fn getCachedTupleTypes(self: *DocumentStore, key: StringListCacheKey) ?CachedTupleTypes {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.tuple_type_cache.get(key);
}

/// Cache a resolved wide type list. The store owns both arrays.
pub fn putCachedTupleTypes(self: *DocumentStore, key: StringListCacheKey, value: CachedTupleTypes) std.mem.Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.tuple_type_cache.count() >= string_list_cache_limit) self.clearTupleTypeCacheLocked();
    const gop = try self.tuple_type_cache.getOrPut(self.allocator, key);
    if (gop.found_existing) {
        self.allocator.free(gop.value_ptr.types);
        self.allocator.free(gop.value_ptr.values);
    }
    gop.value_ptr.* = value;
}

fn clearTupleTypeCacheLocked(self: *DocumentStore) void {
    var it = self.tuple_type_cache.valueIterator();
    while (it.next()) |value| {
        self.allocator.free(value.types);
        self.allocator.free(value.values);
    }
    self.tuple_type_cache.clearRetainingCapacity();
}

pub fn getCachedUnionAlignments(self: *DocumentStore, key: StringListCacheKey) ?[]const u16 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.union_alignment_cache.get(key);
}

/// Cache a resolved wide union alignment list. The store owns the array.
pub fn putCachedUnionAlignments(self: *DocumentStore, key: StringListCacheKey, value: []const u16) std.mem.Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.union_alignment_cache.count() >= string_list_cache_limit) self.clearUnionAlignmentCacheLocked();
    const gop = try self.union_alignment_cache.getOrPut(self.allocator, key);
    if (gop.found_existing) self.allocator.free(gop.value_ptr.*);
    gop.value_ptr.* = value;
}

fn clearUnionAlignmentCacheLocked(self: *DocumentStore) void {
    var it = self.union_alignment_cache.valueIterator();
    while (it.next()) |value| self.allocator.free(value.*);
    self.union_alignment_cache.clearRetainingCapacity();
}

pub fn getCachedGeneratedFields(self: *DocumentStore, container: u32) ?[]const analysis.GeneratedField {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.generated_field_cache.get(container);
}

/// Cache generated-field metadata for a container. The store owns the array.
pub fn putCachedGeneratedFields(self: *DocumentStore, container: u32, fields: []const analysis.GeneratedField) std.mem.Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.generated_field_cache.count() >= string_list_cache_limit) self.clearGeneratedFieldCacheLocked();
    const gop = try self.generated_field_cache.getOrPut(self.allocator, container);
    if (gop.found_existing) self.allocator.free(gop.value_ptr.*);
    gop.value_ptr.* = fields;
}

fn clearGeneratedFieldCacheLocked(self: *DocumentStore) void {
    var it = self.generated_field_cache.valueIterator();
    while (it.next()) |value| self.allocator.free(value.*);
    self.generated_field_cache.clearRetainingCapacity();
}

pub fn getCachedGeneratedDetails(self: *DocumentStore, container: u32) ?CachedGeneratedDetails {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.generated_detail_cache.get(container);
}

/// Cache rendered detail strings for a generated container. The store owns
/// both arrays.
pub fn putCachedGeneratedDetails(self: *DocumentStore, container: u32, value: CachedGeneratedDetails) std.mem.Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.generated_detail_cache.count() >= string_list_cache_limit) self.clearGeneratedDetailCacheLocked();
    const gop = try self.generated_detail_cache.getOrPut(self.allocator, container);
    if (gop.found_existing) {
        self.allocator.free(gop.value_ptr.bytes);
        self.allocator.free(gop.value_ptr.starts);
        self.allocator.free(gop.value_ptr.sort_bytes);
        self.allocator.free(gop.value_ptr.sort_starts);
    }
    gop.value_ptr.* = value;
}

pub fn getCachedSemanticTokens(self: *DocumentStore, key: StringListCacheKey) ?[]const u32 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.semantic_tokens_cache.get(key);
}

/// Cache an encoded token payload. The store owns a copy of `data`.
pub fn putCachedSemanticTokens(self: *DocumentStore, key: StringListCacheKey, data: []const u32) std.mem.Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.semantic_tokens_cache.count() >= semantic_tokens_cache_limit)
        self.clearSemanticTokensCacheLocked();
    const gop = try self.semantic_tokens_cache.getOrPut(self.allocator, key);
    if (gop.found_existing) freeCachedTokens(self.allocator, gop.value_ptr.*);
    // The buffer is fully overwritten by the memcpy, so skip the safe-mode
    // poison fill; the matching free is raw as well.
    const copy = try analysis.allocUninitialized(u32, self.allocator, data.len);
    @memcpy(copy, data);
    gop.value_ptr.* = copy;
}

pub fn getCachedFoldingRanges(self: *DocumentStore, key: StringListCacheKey) ?[]const lsp.types.FoldingRange {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.folding_ranges_cache.get(key);
}

/// Cache folding ranges. The store owns a copy of `ranges`.
pub fn putCachedFoldingRanges(self: *DocumentStore, key: StringListCacheKey, ranges: []const lsp.types.FoldingRange) std.mem.Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.folding_ranges_cache.count() >= folding_ranges_cache_limit)
        self.clearFoldingRangesCacheLocked();
    const gop = try self.folding_ranges_cache.getOrPut(self.allocator, key);
    if (gop.found_existing) freeCachedRanges(self.allocator, gop.value_ptr.*);
    // The copy is fully overwritten by the memcpy, so skip the safe-mode
    // poison fill; the matching free is raw as well.
    const copy = try analysis.allocUninitialized(lsp.types.FoldingRange, self.allocator, ranges.len);
    @memcpy(copy, ranges);
    gop.value_ptr.* = copy;
}

fn freeCachedRanges(allocator: std.mem.Allocator, ranges: []const lsp.types.FoldingRange) void {
    if (ranges.len == 0) return;
    allocator.rawFree(
        std.mem.sliceAsBytes(@constCast(ranges)),
        .fromByteUnits(@alignOf(lsp.types.FoldingRange)),
        @returnAddress(),
    );
}

fn clearFoldingRangesCacheLocked(self: *DocumentStore) void {
    var it = self.folding_ranges_cache.valueIterator();
    while (it.next()) |value| freeCachedRanges(self.allocator, value.*);
    self.folding_ranges_cache.clearRetainingCapacity();
}

pub fn getCachedInlayHints(self: *DocumentStore, key: RangedCacheKey) ?[]const lsp.types.InlayHint {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return if (self.inlay_hints_cache.get(key)) |cached| cached.hints else null;
}

/// Cache inlay hints. The store owns a deep copy of `hints`; the label and
/// tooltip strings are packed into one backing block so the copy cannot fail
/// halfway through and leave arena pointers in the cache.
pub fn putCachedInlayHints(self: *DocumentStore, key: RangedCacheKey, hints: []const lsp.types.InlayHint) std.mem.Allocator.Error!void {
    if (hints.len > inlay_hints_cache_max_hints) return;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.inlay_hints_cache.count() >= inlay_hints_cache_limit)
        self.clearInlayHintsCacheLocked();
    const gop = try self.inlay_hints_cache.getOrPut(self.allocator, key);

    // Copy before releasing a previous value for this key so a failed
    // allocation cannot leave a freed value in the cache.
    const cached = try copyInlayHints(self.allocator, hints) orelse return;
    if (gop.found_existing) freeCachedInlayHints(self.allocator, gop.value_ptr.*);
    gop.value_ptr.* = cached;
}

/// Copies `hints` into store-owned memory. Returns null when a hint uses a
/// label form the inlay hint builder never emits, so the result is left
/// uncached rather than copied with a second code path.
fn copyInlayHints(allocator: std.mem.Allocator, hints: []const lsp.types.InlayHint) std.mem.Allocator.Error!?CachedInlayHints {
    var string_bytes: usize = 0;
    for (hints) |hint| {
        switch (hint.label) {
            .string => |text| string_bytes += text.len,
            .inlay_hint_label_parts => return null,
        }
        if (hint.tooltip) |tooltip| switch (tooltip) {
            .string => |text| string_bytes += text.len,
            .markup_content => |markup| string_bytes += markup.value.len,
        };
    }

    const strings = try analysis.allocUninitialized(u8, allocator, string_bytes);
    errdefer freeInlayHintStrings(allocator, strings);
    const copy = try analysis.allocUninitialized(lsp.types.InlayHint, allocator, hints.len);
    errdefer freeInlayHintsArray(allocator, copy);

    var at: usize = 0;
    for (hints, copy) |src, *dst| {
        dst.* = src;
        const label_len = src.label.string.len;
        @memcpy(strings[at..][0..label_len], src.label.string);
        dst.label = .{ .string = strings[at..][0..label_len] };
        at += label_len;
        if (src.tooltip) |tooltip| {
            dst.tooltip = switch (tooltip) {
                .string => |text| blk: {
                    @memcpy(strings[at..][0..text.len], text);
                    const copied = strings[at..][0..text.len];
                    at += text.len;
                    break :blk .{ .string = copied };
                },
                .markup_content => |markup| blk: {
                    @memcpy(strings[at..][0..markup.value.len], markup.value);
                    const copied = strings[at..][0..markup.value.len];
                    at += markup.value.len;
                    break :blk .{ .markup_content = .{ .kind = markup.kind, .value = copied } };
                },
            };
        }
    }
    std.debug.assert(at == string_bytes);
    return .{ .hints = copy, .strings = strings };
}

fn freeInlayHintStrings(allocator: std.mem.Allocator, strings: []u8) void {
    if (strings.len == 0) return;
    allocator.rawFree(strings, .of(u8), @returnAddress());
}

fn freeCachedInlayHints(allocator: std.mem.Allocator, cached: CachedInlayHints) void {
    freeInlayHintStrings(allocator, cached.strings);
    freeInlayHintsArray(allocator, @constCast(cached.hints));
}

fn freeInlayHintsArray(allocator: std.mem.Allocator, hints: []lsp.types.InlayHint) void {
    if (hints.len == 0) return;
    allocator.rawFree(
        std.mem.sliceAsBytes(hints),
        .fromByteUnits(@alignOf(lsp.types.InlayHint)),
        @returnAddress(),
    );
}

fn clearInlayHintsCacheLocked(self: *DocumentStore) void {
    var it = self.inlay_hints_cache.valueIterator();
    while (it.next()) |value| freeCachedInlayHints(self.allocator, value.*);
    self.inlay_hints_cache.clearRetainingCapacity();
}

pub fn getCachedHighlights(self: *DocumentStore, key: HighlightCacheKey) ?[]const lsp.types.DocumentHighlight {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.highlight_cache.get(key);
}

/// Cache document highlights for one symbol and document version. The store
/// owns a copy of the ranges.
pub fn putCachedHighlights(
    self: *DocumentStore,
    key: HighlightCacheKey,
    highlights: []const lsp.types.DocumentHighlight,
) std.mem.Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.highlight_cache.count() >= highlight_cache_limit) {
        self.clearHighlightCacheLocked();
    }
    const copy = try self.allocator.dupe(lsp.types.DocumentHighlight, highlights);
    errdefer self.allocator.free(copy);
    const gop = try self.highlight_cache.getOrPut(self.allocator, key);
    if (gop.found_existing) self.allocator.free(gop.value_ptr.*);
    gop.value_ptr.* = copy;
}

fn clearHighlightCacheLocked(self: *DocumentStore) void {
    var it = self.highlight_cache.valueIterator();
    while (it.next()) |value| self.allocator.free(value.*);
    self.highlight_cache.clearRetainingCapacity();
}

pub fn getCachedReferences(self: *DocumentStore, key: ReferencesCacheKey) ?[]const CachedReferenceLocation {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.references_cache.get(key);
}

/// Cache reference locations for one symbol and document version. The store
/// owns a copy of every URI string.
pub fn putCachedReferences(
    self: *DocumentStore,
    key: ReferencesCacheKey,
    locations: []const lsp.types.Location,
) std.mem.Allocator.Error!void {
    if (locations.len > references_cache_max_locations) return;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.references_cache.count() >= references_cache_limit) {
        self.clearReferencesCacheLocked();
    }
    const copy = try self.allocator.alloc(CachedReferenceLocation, locations.len);
    var initialized: usize = 0;
    errdefer {
        for (copy[0..initialized]) |location| self.allocator.free(location.uri);
        self.allocator.free(copy);
    }
    for (locations, copy) |location, *cached| {
        cached.* = .{
            .uri = try self.allocator.dupe(u8, location.uri),
            .range = location.range,
        };
        initialized += 1;
    }
    const gop = try self.references_cache.getOrPut(self.allocator, key);
    if (gop.found_existing) freeCachedReferenceLocations(self.allocator, gop.value_ptr.*);
    gop.value_ptr.* = copy;
}

fn freeCachedReferenceLocations(allocator: std.mem.Allocator, locations: []const CachedReferenceLocation) void {
    for (locations) |location| allocator.free(location.uri);
    allocator.free(locations);
}

fn clearReferencesCacheLocked(self: *DocumentStore) void {
    var it = self.references_cache.valueIterator();
    while (it.next()) |value| freeCachedReferenceLocations(self.allocator, value.*);
    self.references_cache.clearRetainingCapacity();
}

pub fn getTokenClassification(self: *DocumentStore, creation_id: u64) ?CachedTokenClassification {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.token_classifications.items) |entry| {
        if (entry.creation_id == creation_id) return entry;
    }
    return null;
}

/// Cache the semantic token classes of one structural document version. The
/// store takes ownership of `types` and `mods`.
pub fn putTokenClassification(self: *DocumentStore, classification: CachedTokenClassification) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.token_classifications.items) |*entry| {
        if (entry.creation_id == classification.creation_id) {
            freeTokenClassification(self.allocator, entry.*);
            entry.* = classification;
            return;
        }
    }
    if (self.token_classifications.items.len >= token_classification_cache_limit) {
        const oldest = self.token_classifications.orderedRemove(0);
        freeTokenClassification(self.allocator, oldest);
    }
    self.token_classifications.append(self.allocator, classification) catch {
        freeTokenClassification(self.allocator, classification);
    };
}

/// Drops the cached classes of a closed handle.
pub fn removeTokenClassification(self: *DocumentStore, creation_id: u64) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.token_classifications.items, 0..) |entry, index| {
        if (entry.creation_id != creation_id) continue;
        const removed = self.token_classifications.orderedRemove(index);
        freeTokenClassification(self.allocator, removed);
        return;
    }
}

fn freeTokenClassification(allocator: std.mem.Allocator, classification: CachedTokenClassification) void {
    allocator.free(classification.types);
    allocator.free(classification.mods);
    allocator.free(classification.lengths);
    allocator.free(classification.tokens);
}

fn clearTokenClassificationsLocked(self: *DocumentStore) void {
    for (self.token_classifications.items) |entry| freeTokenClassification(self.allocator, entry);
    self.token_classifications.clearRetainingCapacity();
}

pub fn getInlayHintTokens(self: *DocumentStore, creation_id: u64) ?CachedInlayHintTokens {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.inlay_hint_tokens.items) |entry| {
        if (entry.creation_id == creation_id) return entry;
    }
    return null;
}

/// Cache inlay hints as tokens. The store takes ownership of `hints` and
/// `strings`.
pub fn putInlayHintTokens(self: *DocumentStore, entry: CachedInlayHintTokens) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.inlay_hint_tokens.items) |*existing| {
        if (existing.creation_id == entry.creation_id) {
            freeInlayHintTokens(self.allocator, existing.*);
            existing.* = entry;
            return;
        }
    }
    if (self.inlay_hint_tokens.items.len >= inlay_hint_token_cache_limit) {
        const oldest = self.inlay_hint_tokens.orderedRemove(0);
        freeInlayHintTokens(self.allocator, oldest);
    }
    self.inlay_hint_tokens.append(self.allocator, entry) catch {
        freeInlayHintTokens(self.allocator, entry);
    };
}

pub fn removeInlayHintTokens(self: *DocumentStore, creation_id: u64) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.inlay_hint_tokens.items, 0..) |entry, index| {
        if (entry.creation_id != creation_id) continue;
        const removed = self.inlay_hint_tokens.orderedRemove(index);
        freeInlayHintTokens(self.allocator, removed);
        return;
    }
}

fn freeInlayHintTokens(allocator: std.mem.Allocator, entry: CachedInlayHintTokens) void {
    allocator.free(entry.hints);
    allocator.free(entry.strings);
}

fn clearInlayHintTokensLocked(self: *DocumentStore) void {
    for (self.inlay_hint_tokens.items) |entry| freeInlayHintTokens(self.allocator, entry);
    self.inlay_hint_tokens.clearRetainingCapacity();
}

pub fn getDocumentSymbolTokens(self: *DocumentStore, creation_id: u64) ?CachedDocumentSymbols {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.document_symbol_tokens.items) |entry| {
        if (entry.creation_id == creation_id) return entry;
    }
    return null;
}

/// Cache document symbols as tokens. The store takes ownership of `symbols`
/// and `strings`.
pub fn putDocumentSymbolTokens(self: *DocumentStore, entry: CachedDocumentSymbols) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.document_symbol_tokens.items) |*existing| {
        if (existing.creation_id == entry.creation_id) {
            freeDocumentSymbolTokens(self.allocator, existing.*);
            existing.* = entry;
            return;
        }
    }
    if (self.document_symbol_tokens.items.len >= document_symbol_token_cache_limit) {
        const oldest = self.document_symbol_tokens.orderedRemove(0);
        freeDocumentSymbolTokens(self.allocator, oldest);
    }
    self.document_symbol_tokens.append(self.allocator, entry) catch {
        freeDocumentSymbolTokens(self.allocator, entry);
    };
}

pub fn removeDocumentSymbolTokens(self: *DocumentStore, creation_id: u64) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.document_symbol_tokens.items, 0..) |entry, index| {
        if (entry.creation_id != creation_id) continue;
        const removed = self.document_symbol_tokens.orderedRemove(index);
        freeDocumentSymbolTokens(self.allocator, removed);
        return;
    }
}

fn freeDocumentSymbolTokens(allocator: std.mem.Allocator, entry: CachedDocumentSymbols) void {
    allocator.free(entry.symbols);
    allocator.free(entry.strings);
}

fn clearDocumentSymbolTokensLocked(self: *DocumentStore) void {
    for (self.document_symbol_tokens.items) |entry| freeDocumentSymbolTokens(self.allocator, entry);
    self.document_symbol_tokens.clearRetainingCapacity();
}

pub fn getHighlightTokens(self: *DocumentStore, creation_id: u64) ?CachedHighlightTokens {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.highlight_tokens.items) |entry| {
        if (entry.creation_id == creation_id) return entry;
    }
    return null;
}

/// Cache highlight occurrence tokens. The store takes ownership of `tokens`.
pub fn putHighlightTokens(self: *DocumentStore, entry: CachedHighlightTokens) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.highlight_tokens.items) |*existing| {
        if (existing.creation_id == entry.creation_id) {
            self.allocator.free(existing.tokens);
            existing.* = entry;
            return;
        }
    }
    if (self.highlight_tokens.items.len >= highlight_token_cache_limit) {
        const oldest = self.highlight_tokens.orderedRemove(0);
        self.allocator.free(oldest.tokens);
    }
    self.highlight_tokens.append(self.allocator, entry) catch {
        self.allocator.free(entry.tokens);
    };
}

pub fn removeHighlightTokens(self: *DocumentStore, creation_id: u64) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.highlight_tokens.items, 0..) |entry, index| {
        if (entry.creation_id != creation_id) continue;
        const removed = self.highlight_tokens.orderedRemove(index);
        self.allocator.free(removed.tokens);
        return;
    }
}

fn clearHighlightTokensLocked(self: *DocumentStore) void {
    for (self.highlight_tokens.items) |entry| self.allocator.free(entry.tokens);
    self.highlight_tokens.clearRetainingCapacity();
}

pub fn getFoldingRangeTokens(self: *DocumentStore, creation_id: u64) ?CachedFoldingRangeTokens {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.folding_range_tokens.items) |entry| {
        if (entry.creation_id == creation_id) return entry;
    }
    return null;
}

/// Cache token-based folding ranges. The store takes ownership of `ranges`.
pub fn putFoldingRangeTokens(self: *DocumentStore, entry: CachedFoldingRangeTokens) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.folding_range_tokens.items) |*existing| {
        if (existing.creation_id == entry.creation_id) {
            self.allocator.free(existing.ranges);
            self.allocator.free(existing.token_lengths);
            existing.* = entry;
            return;
        }
    }
    if (self.folding_range_tokens.items.len >= folding_range_token_cache_limit) {
        const oldest = self.folding_range_tokens.orderedRemove(0);
        self.allocator.free(oldest.ranges);
        self.allocator.free(oldest.token_lengths);
    }
    self.folding_range_tokens.append(self.allocator, entry) catch {
        self.allocator.free(entry.ranges);
        self.allocator.free(entry.token_lengths);
    };
}

/// Records one trivia-only edit for the cached token ranges. Returns false
/// (and drops the entry) once too many edits accumulated.
pub fn appendFoldingRangeShift(
    self: *DocumentStore,
    creation_id: u64,
    structural_generation: u32,
    old_end: usize,
    delta: i64,
) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.folding_range_tokens.items, 0..) |*entry, index| {
        if (entry.creation_id != creation_id) continue;
        if (entry.structural_generation != structural_generation or
            entry.shift_count >= folding_range_shift_limit or
            old_end > std.math.maxInt(u32) or
            delta < std.math.minInt(i32) or delta > std.math.maxInt(i32))
        {
            const removed = self.folding_range_tokens.orderedRemove(index);
            self.allocator.free(removed.ranges);
            self.allocator.free(removed.token_lengths);
            return;
        }
        entry.shifts[entry.shift_count] = .{
            .old_end = @intCast(old_end),
            .delta = @intCast(delta),
        };
        entry.shift_count += 1;
        return;
    }
}

pub fn removeFoldingRangeTokens(self: *DocumentStore, creation_id: u64) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.folding_range_tokens.items, 0..) |entry, index| {
        if (entry.creation_id != creation_id) continue;
        const removed = self.folding_range_tokens.orderedRemove(index);
        self.allocator.free(removed.ranges);
        self.allocator.free(removed.token_lengths);
        return;
    }
}

fn clearFoldingRangeTokensLocked(self: *DocumentStore) void {
    for (self.folding_range_tokens.items) |entry| {
        self.allocator.free(entry.ranges);
        self.allocator.free(entry.token_lengths);
    }
    self.folding_range_tokens.clearRetainingCapacity();
}

pub fn getCachedSemanticTokensRange(self: *DocumentStore, key: RangedCacheKey) ?[]const u32 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.semantic_tokens_range_cache.get(key);
}

/// Cache an encoded range token payload. The store owns a copy of `data`.
pub fn putCachedSemanticTokensRange(self: *DocumentStore, key: RangedCacheKey, data: []const u32) std.mem.Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.semantic_tokens_range_cache.count() >= semantic_tokens_range_cache_limit)
        self.clearSemanticTokensRangeCacheLocked();
    const gop = try self.semantic_tokens_range_cache.getOrPut(self.allocator, key);
    // The copy is allocated before releasing a previous value for this key so
    // a failed allocation cannot leave a freed value in the cache.
    const copy = try analysis.allocUninitialized(u32, self.allocator, data.len);
    @memcpy(copy, data);
    if (gop.found_existing) freeCachedTokens(self.allocator, gop.value_ptr.*);
    gop.value_ptr.* = copy;
}

fn clearSemanticTokensRangeCacheLocked(self: *DocumentStore) void {
    var it = self.semantic_tokens_range_cache.valueIterator();
    while (it.next()) |value| freeCachedTokens(self.allocator, value.*);
    self.semantic_tokens_range_cache.clearRetainingCapacity();
}

test "cached inlay hints deep-copy labels and tooltips" {
    const allocator = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    const arena_allocator = arena.allocator();

    const label = try arena_allocator.dupe(u8, ": usize");
    const tooltip_text = try arena_allocator.dupe(u8, "```zig\nnoalias T\n```");
    const hints = try arena_allocator.alloc(lsp.types.InlayHint, 2);
    hints[0] = .{
        .position = .{ .line = 1, .character = 2 },
        .label = .{ .string = label },
        .kind = .Type,
    };
    hints[1] = .{
        .position = .{ .line = 3, .character = 4 },
        .label = .{ .string = label },
        .kind = .Parameter,
        .tooltip = .{ .markup_content = .{ .kind = .markdown, .value = tooltip_text } },
    };

    const cached = (try copyInlayHints(allocator, hints)).?;
    // Releasing the arena before inspecting the copy proves that no cached
    // pointer borrows the request arena.
    arena.deinit();
    defer freeCachedInlayHints(allocator, cached);

    try std.testing.expectEqual(@as(usize, 2), cached.hints.len);
    try std.testing.expectEqualStrings(": usize", cached.hints[0].label.string);
    try std.testing.expectEqualStrings(": usize", cached.hints[1].label.string);
    try std.testing.expectEqualStrings("```zig\nnoalias T\n```", cached.hints[1].tooltip.?.markup_content.value);
    try std.testing.expectEqual(lsp.types.InlayHint.Kind.Type, cached.hints[0].kind.?);
    try std.testing.expectEqual(@as(u32, 3), cached.hints[1].position.line);
}

pub fn getCachedDocumentSymbols(self: *DocumentStore, key: StringListCacheKey) ?[]const lsp.types.DocumentSymbol {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.document_symbols_cache.get(key);
}

/// Cache a document symbol tree. The store owns a deep copy of `symbols`.
pub fn putCachedDocumentSymbols(self: *DocumentStore, key: StringListCacheKey, symbols: []const lsp.types.DocumentSymbol) std.mem.Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.document_symbols_cache.count() >= document_symbols_cache_limit)
        self.clearDocumentSymbolsCacheLocked();
    const gop = try self.document_symbols_cache.getOrPut(self.allocator, key);
    if (gop.found_existing) freeDocumentSymbols(self.allocator, gop.value_ptr.*);
    gop.value_ptr.* = try cloneDocumentSymbols(self.allocator, symbols);
}

fn cloneDocumentSymbols(allocator: std.mem.Allocator, symbols: []const lsp.types.DocumentSymbol) std.mem.Allocator.Error![]lsp.types.DocumentSymbol {
    // The copy is fully overwritten by the memcpy below, so skip the
    // safe-mode poison fill.
    const copy = try analysis.allocUninitialized(lsp.types.DocumentSymbol, allocator, symbols.len);
    @memcpy(copy, symbols);
    var cloned: usize = 0;
    errdefer {
        for (copy[0..cloned]) |symbol| {
            if (symbol.children) |children| freeDocumentSymbols(allocator, children);
        }
        freeDocumentSymbolArray(allocator, copy);
    }
    for (copy) |*symbol| {
        if (symbol.children) |children| {
            symbol.children = try cloneDocumentSymbols(allocator, children);
            cloned += 1;
        }
    }
    return copy;
}

fn freeDocumentSymbolArray(allocator: std.mem.Allocator, symbols: []const lsp.types.DocumentSymbol) void {
    // The arrays come from `analysis.allocUninitialized`, so free them
    // without the safe-mode poison pass. Empty arrays were never allocated.
    if (symbols.len == 0) return;
    allocator.rawFree(
        std.mem.sliceAsBytes(@constCast(symbols)),
        .fromByteUnits(@alignOf(lsp.types.DocumentSymbol)),
        @returnAddress(),
    );
}

fn freeDocumentSymbols(allocator: std.mem.Allocator, symbols: []const lsp.types.DocumentSymbol) void {
    for (symbols) |symbol| {
        if (symbol.children) |children| freeDocumentSymbols(allocator, children);
    }
    freeDocumentSymbolArray(allocator, symbols);
}

fn clearDocumentSymbolsCacheLocked(self: *DocumentStore) void {
    var it = self.document_symbols_cache.valueIterator();
    while (it.next()) |value| freeDocumentSymbols(self.allocator, value.*);
    self.document_symbols_cache.clearRetainingCapacity();
}

fn freeCachedTokens(allocator: std.mem.Allocator, data: []const u32) void {
    if (data.len == 0) return;
    allocator.rawFree(
        std.mem.sliceAsBytes(@constCast(data)),
        .fromByteUnits(@alignOf(u32)),
        @returnAddress(),
    );
}

fn clearSemanticTokensCacheLocked(self: *DocumentStore) void {
    var it = self.semantic_tokens_cache.valueIterator();
    while (it.next()) |value| freeCachedTokens(self.allocator, value.*);
    self.semantic_tokens_cache.clearRetainingCapacity();
}

fn clearGeneratedDetailCacheLocked(self: *DocumentStore) void {
    var it = self.generated_detail_cache.valueIterator();
    while (it.next()) |value| {
        self.allocator.free(value.bytes);
        self.allocator.free(value.starts);
        self.allocator.free(value.sort_bytes);
        self.allocator.free(value.sort_starts);
    }
    self.generated_detail_cache.clearRetainingCapacity();
}

pub fn getCachedUnionSafety(self: *DocumentStore, key: StringListCacheKey) ??bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.union_safety_cache.get(key);
}

pub fn putCachedUnionSafety(self: *DocumentStore, key: StringListCacheKey, value: ?bool) std.mem.Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.union_safety_cache.count() >= string_list_cache_limit)
        self.union_safety_cache.clearRetainingCapacity();
    try self.union_safety_cache.put(self.allocator, key, value);
}

pub fn bumpAnalysisGeneration(self: *DocumentStore) void {
    _ = self.analysis_generation.fetchAdd(1, .monotonic);
}

pub fn getAnalysisGeneration(self: *DocumentStore) u32 {
    return self.analysis_generation.load(.monotonic);
}

pub fn getCachedTypeFunctionResult(self: *DocumentStore, key: StringListCacheKey) ?CachedTypeFunctionResult {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.type_function_result_cache.get(key);
}

pub fn putCachedTypeFunctionResult(self: *DocumentStore, key: StringListCacheKey, value: CachedTypeFunctionResult) std.mem.Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.type_function_result_cache.count() >= string_list_cache_limit)
        self.type_function_result_cache.clearRetainingCapacity();
    try self.type_function_result_cache.put(self.allocator, key, value);
}

pub fn getCachedFieldAccessType(self: *DocumentStore, key: FieldAccessTypeCacheKey) ?CachedTypeFunctionResult {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.field_access_type_cache.get(key);
}

pub fn putCachedFieldAccessType(self: *DocumentStore, key: FieldAccessTypeCacheKey, value: CachedTypeFunctionResult) std.mem.Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.field_access_type_cache.count() >= string_list_cache_limit)
        self.field_access_type_cache.clearRetainingCapacity();
    try self.field_access_type_cache.put(self.allocator, key, value);
}

pub fn getCachedNeedsEvaluation(self: *DocumentStore, key: StringListCacheKey) ?bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.needs_evaluation_cache.get(key);
}

pub fn putCachedNeedsEvaluation(self: *DocumentStore, key: StringListCacheKey, value: bool) std.mem.Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.needs_evaluation_cache.count() >= string_list_cache_limit)
        self.needs_evaluation_cache.clearRetainingCapacity();
    try self.needs_evaluation_cache.put(self.allocator, key, value);
}

pub fn getHandle(self: *DocumentStore, uri: Uri) ?*Handle {
    const future = future: {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        break :future self.handles.get(uri) orelse return null;
    };
    return future.await(self.io) catch return null;
}

const ReadFileError = std.mem.Allocator.Error || std.Io.Cancelable || std.Io.File.OpenError || std.Io.File.Reader.Error || error{StreamTooLong};

/// Must satisfy `uri.isFileScheme()`.
fn readFile(self: *DocumentStore, uri: Uri) ReadFileError![:0]u8 {
    return self.readFileAlloc(self.allocator, uri);
}

/// Must satisfy `uri.isFileScheme()`. Caller owns the returned memory.
pub fn readFileAlloc(self: *DocumentStore, allocator: std.mem.Allocator, uri: Uri) ReadFileError![:0]u8 {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const file_path = uri.toFsPath(allocator) catch |err| switch (err) {
        error.UnsupportedScheme => unreachable,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer allocator.free(file_path);

    const dir, const sub_path = blk: {
        if (builtin.target.cpu.arch.isWasm() and !builtin.link_libc) {
            for (self.config.wasi_preopens.map.keys()[3..], 3..) |name, i| {
                const preopen_dir: std.Io.Dir = .{ .handle = @intCast(i) };
                const preopen_path = std.mem.trimEnd(u8, name, "/");

                if (!std.mem.startsWith(u8, file_path, preopen_path)) continue;
                if (!std.mem.startsWith(u8, file_path[preopen_path.len..], "/")) continue;

                break :blk .{ preopen_dir, std.mem.trimStart(u8, file_path[preopen_path.len..], "/") };
            }
        }
        break :blk .{ std.Io.Dir.cwd(), file_path };
    };

    return try dir.readFileAllocOptions(
        self.io,
        sub_path,
        allocator,
        .limited(std.zig.max_src_size),
        .of(u8),
        0,
    );
}

/// Returns a handle to the given document
/// Will load the document from disk if it hasn't been already
/// **Thread safe** takes an exclusive lock
/// This function does not protect against data races from modifying the Handle
pub fn getOrLoadHandle(self: *DocumentStore, uri: Uri) error{ Canceled, OutOfMemory }!?*Handle {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (!uri.isFileScheme()) return self.getHandle(uri);
    return self.createAndStoreDocument(
        uri,
        .uri,
        .{
            .lsp_synced = false,
            .override = false,
            .load_build_file_behaviour = .never,
        },
    ) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        else => return null,
    };
}

/// **Thread safe** takes a shared lock
/// This function does not protect against data races from modifying the BuildFile
pub fn getBuildFile(self: *DocumentStore, uri: Uri) ?*BuildFile {
    comptime std.debug.assert(supports_build_system);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.build_files.get(uri);
}

/// invalidates any pointers into `DocumentStore.build_files`
/// **Thread safe** takes an exclusive lock
/// This function does not protect against data races from modifying the BuildFile
fn getOrLoadBuildFile(self: *DocumentStore, uri: Uri) error{ Canceled, OutOfMemory }!*BuildFile {
    comptime std.debug.assert(supports_build_system);

    if (self.getBuildFile(uri)) |build_file| return build_file;

    const new_build_file: *BuildFile = blk: {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        const gop = try self.build_files.getOrPut(self.allocator, uri);
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer self.build_files.swapRemoveAt(gop.index);

        gop.value_ptr.* = try self.allocator.create(BuildFile);
        errdefer self.allocator.destroy(gop.value_ptr.*);

        gop.value_ptr.*.* = try self.createBuildFile(uri);
        gop.key_ptr.* = gop.value_ptr.*.uri;
        break :blk gop.value_ptr.*;
    };

    // this code path is only reached when the build file is new

    self.invalidateBuildFile(new_build_file.uri);

    return new_build_file;
}

/// Opens a document that is synced over the LSP protocol (`textDocument/didOpen`).
/// **Not thread safe**
pub fn openLspSyncedDocument(self: *DocumentStore, uri: Uri, text: []const u8) error{ Canceled, OutOfMemory }!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (self.getHandle(uri)) |handle| {
        if (handle.lsp_synced) {
            log.warn("Document already open: {s}", .{uri.raw});
        }
    }

    const duped_text = try self.allocator.dupeSentinel(u8, text, 0);
    _ = self.createAndStoreDocument(
        uri,
        .{ .text = duped_text },
        .{
            .lsp_synced = true,
            .override = true,
            .load_build_file_behaviour = .load_but_dont_update,
        },
    ) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        else => unreachable,
    };
}

/// Closes a document that has been synced over the LSP protocol (`textDocument/didClose`).
/// **Not thread safe**
pub fn closeLspSyncedDocument(self: *DocumentStore, uri: Uri) void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const handle_index = self.handles.getIndex(uri) orelse {
        log.warn("Document not found: {s}", .{uri.raw});
        return;
    };
    defer self.handles.swapRemoveAt(handle_index);

    const handle_uri = self.handles.keys()[handle_index];
    defer handle_uri.deinit(self.allocator);

    const handle_future = self.handles.values()[handle_index];
    defer self.allocator.destroy(handle_future);

    if (handle_future.await(self.io)) |handle| {
        if (!handle.lsp_synced) {
            log.warn("Document already closed: {s}", .{uri.raw});
        }
        self.removeTokenClassification(handle.creation_id);
        self.removeInlayHintTokens(handle.creation_id);
        self.removeDocumentSymbolTokens(handle.creation_id);
        self.removeHighlightTokens(handle.creation_id);
        self.removeFoldingRangeTokens(handle.creation_id);
        handle.deinit(self.allocator);
    } else |_| {}
}

/// Updates a document that is synced over the LSP protocol (`textDocument/didChange`).
/// Takes ownership of `new_text` which has to be allocated with this DocumentStore's allocator.
/// **Not thread safe**
pub fn refreshLspSyncedDocument(self: *DocumentStore, uri: Uri, new_text: [:0]const u8) error{ Canceled, OutOfMemory }!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (self.getHandle(uri)) |old_handle| {
        if (!old_handle.lsp_synced) {
            log.warn("Document modified without being opened: {s}", .{uri.raw});
        }
    } else {
        log.warn("Document modified without being opened: {s}", .{uri.raw});
    }

    _ = self.createAndStoreDocument(
        uri,
        .{ .text = new_text },
        .{
            .lsp_synced = true,
            .override = true,
            .load_build_file_behaviour = .only_update,
        },
    ) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        else => unreachable,
    };
}

/// Refreshes a document from the file system, unless said document is synced over the LSP protocol.
/// **Not thread safe**
pub fn refreshDocumentFromFileSystem(self: *DocumentStore, uri: Uri, should_delete: bool) error{ Canceled, OutOfMemory }!bool {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (should_delete) {
        const index = self.handles.getIndex(uri) orelse return false;
        const handle_future = self.handles.values()[index];
        const handle = handle_future.await(self.io) catch return false;
        if (handle.lsp_synced) return false;
        self.handles.swapRemoveAt(index);
        self.removeTokenClassification(handle.creation_id);
        self.removeInlayHintTokens(handle.creation_id);
        self.removeDocumentSymbolTokens(handle.creation_id);
        self.removeHighlightTokens(handle.creation_id);
        self.removeFoldingRangeTokens(handle.creation_id);
        handle.uri.deinit(self.allocator);
        handle.deinit(self.allocator);
        self.allocator.destroy(handle_future);
    } else {
        if (self.getHandle(uri)) |handle| {
            if (handle.lsp_synced) return false;
        } else return false;
        if (!uri.isFileScheme()) return false;
        _ = self.createAndStoreDocument(
            uri,
            .uri,
            .{
                .lsp_synced = false,
                .override = true,
                .load_build_file_behaviour = .only_update,
            },
        ) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => return false,
        };
    }

    return true;
}

/// Invalidates a build files.
/// **Thread safe** takes a shared lock
pub fn invalidateBuildFile(self: *DocumentStore, build_file_uri: Uri) void {
    comptime std.debug.assert(supports_build_system);

    const build_file = self.getBuildFile(build_file_uri) orelse return;

    if (self.config.zig_exe_path == null or
        self.config.build_runner_path == null or
        self.config.global_cache_dir == null or
        self.config.zig_lib_dir == null)
    {
        build_file.impl.initial_config_ready.set(self.io);
        return;
    }

    self.wait_group.async(self.io, invalidateBuildFileWorker, .{ self, build_file });
}

const LoadDirectoryError = error{UnsupportedScheme} || std.mem.Allocator.Error || std.Io.Dir.OpenError;

pub fn loadDirectoryRecursive(store: *DocumentStore, directory_uri: Uri) LoadDirectoryError!usize {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const workspace_path = try directory_uri.toFsPath(store.allocator);
    defer store.allocator.free(workspace_path);

    var workspace_dir = try std.Io.Dir.cwd().openDir(store.io, workspace_path, .{ .iterate = true });
    defer workspace_dir.close(store.io);

    var walker = try workspace_dir.walk(store.allocator);
    defer walker.deinit();

    const getOrLoadHandleVoid = struct {
        fn getOrLoadHandleVoid(
            s: *DocumentStore,
            uri: Uri,
            did_out_of_memory: *std.atomic.Value(bool),
        ) std.Io.Cancelable!void {
            _ = s.getOrLoadHandle(uri) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.OutOfMemory => did_out_of_memory.store(true, .release),
            };
            uri.deinit(s.allocator);
        }
    }.getOrLoadHandleVoid;

    var group: std.Io.Group = .init;
    var did_out_of_memory: std.atomic.Value(bool) = .init(false);

    var file_count: usize = 0;
    while (try walker.next(store.io)) |entry| {
        if (entry.kind == .directory) {
            // Keep in sync with `loadTrigramStores`
            if (std.mem.startsWith(u8, entry.basename, ".") or
                std.mem.eql(u8, entry.basename, "zig-cache") or
                std.mem.eql(u8, entry.basename, "zig-pkg"))
            {
                walker.leave(store.io);
            }
            continue;
        }
        if (!std.mem.eql(u8, std.Io.Dir.path.extension(entry.basename), ".zig")) continue;

        file_count += 1;

        const path = try std.Io.Dir.path.join(store.allocator, &.{ workspace_path, entry.path });
        defer store.allocator.free(path);

        const uri: Uri = try .fromPath(store.allocator, path);
        errdefer comptime unreachable;

        group.async(store.io, getOrLoadHandleVoid, .{ store, uri, &did_out_of_memory });
    }
    try group.await(store.io);

    if (did_out_of_memory.load(.acquire)) return error.OutOfMemory;

    return file_count;
}

pub fn loadTrigramStores(
    store: *DocumentStore,
    filter_uris: []const Uri.SchemeAndPath,
) error{ OutOfMemory, Canceled }![]*DocumentStore.Handle {
    var handles = try store.loadTrigramStoreList(filter_uris, store.allocator, 0);
    defer handles.deinit(store.allocator);
    return try handles.toOwnedSlice(store.allocator);
}

/// The caller owns the returned list and must deinitialize it with
/// `list_allocator`. `capacity_hint` is applied lazily after the first match.
pub fn loadTrigramStoreList(
    store: *DocumentStore,
    filter_uris: []const Uri.SchemeAndPath,
    list_allocator: std.mem.Allocator,
    capacity_hint: usize,
) error{ OutOfMemory, Canceled }!std.ArrayList(*DocumentStore.Handle) {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    var handles: std.ArrayList(*DocumentStore.Handle) = .empty;
    errdefer handles.deinit(list_allocator);

    {
        var iterator: HandleIterator = .{ .store = store };
        while (iterator.next()) |handle| {
            if (!mayHaveWorkspaceSymbols(&handle.tree)) continue;
            const uri = handle.uri.schemeAndPath();
            if (!matchesWorkspaceSymbolFilter(uri, filter_uris)) continue;
            if (handle.trigram_store.getOrNull(handle)) |trigram_store| {
                if (trigram_store.isEmpty()) continue;
            }
            if (handles.capacity == 0 and capacity_hint != 0) {
                try handles.ensureTotalCapacityPrecise(list_allocator, @min(iterator.initial_count, capacity_hint));
            }
            try handles.append(list_allocator, handle);
        }
    }

    const loadTrigramStore = struct {
        fn loadTrigramStore(
            handle: *DocumentStore.Handle,
            did_out_of_memory: *std.atomic.Value(bool),
        ) void {
            _ = handle.trigram_store.get(handle) catch |err| switch (err) {
                error.OutOfMemory => {
                    did_out_of_memory.store(true, .release);
                    return;
                },
            };
        }
    }.loadTrigramStore;

    var group: std.Io.Group = .init;
    var did_out_of_memory: std.atomic.Value(bool) = .init(false);

    for (handles.items) |handle| {
        const has_trigram_store = handle.trigram_store.getOrNull(handle) != null;
        if (has_trigram_store) continue;
        group.async(store.io, loadTrigramStore, .{ handle, &did_out_of_memory });
    }
    try group.await(store.io);

    if (did_out_of_memory.load(.acquire)) return error.OutOfMemory;

    removeEmptyTrigramStores(&handles);

    return handles;
}

fn removeEmptyTrigramStores(handles: *std.ArrayList(*DocumentStore.Handle)) void {
    var write_index: usize = 0;
    for (handles.items) |handle| {
        if (handle.trigram_store.getCached().isEmpty()) continue;
        handles.items[write_index] = handle;
        write_index += 1;
    }
    handles.shrinkRetainingCapacity(write_index);
}

fn mayHaveWorkspaceSymbols(tree: *const Ast) bool {
    return tree.rootDecls().len != 0;
}

test removeEmptyTrigramStores {
    const empty_store: TrigramStore = .{
        .filter_buckets = null,
        .trigram_to_declarations = .empty,
        .postings = &.{},
        .declarations = .empty,
    };
    var nonempty_store = empty_store;
    nonempty_store.declarations.len = 1;

    var first: Handle = .dead;
    first.trigram_store.value = nonempty_store;
    var empty: Handle = .dead;
    empty.trigram_store.value = empty_store;
    var second: Handle = .dead;
    second.trigram_store.value = nonempty_store;

    var storage = [_]*Handle{ &first, &empty, &second };
    var handles: std.ArrayList(*Handle) = .{ .items = &storage, .capacity = storage.len };
    removeEmptyTrigramStores(&handles);

    try std.testing.expectEqual(@as(usize, 2), handles.items.len);
    try std.testing.expectEqual(&first, handles.items[0]);
    try std.testing.expectEqual(&second, handles.items[1]);
}

test mayHaveWorkspaceSymbols {
    const allocator = std.testing.allocator;
    inline for (.{ "", "// comment only\n" }) |source| {
        var tree = try Ast.parse(allocator, source, .zig);
        defer tree.deinit(allocator);
        try std.testing.expect(!mayHaveWorkspaceSymbols(&tree));
    }

    var tree = try Ast.parse(allocator, "const symbol = 0;", .zig);
    defer tree.deinit(allocator);
    try std.testing.expect(mayHaveWorkspaceSymbols(&tree));
}

fn matchesWorkspaceSymbolFilter(uri: Uri.SchemeAndPath, filter_uris: []const Uri.SchemeAndPath) bool {
    for (filter_uris) |filter_uri| {
        if (!std.ascii.eqlIgnoreCase(uri.scheme, filter_uri.scheme)) continue;
        if (std.mem.startsWith(u8, uri.path, filter_uri.path)) break;
    } else return false;

    return !hasExcludedWorkspaceComponent(uri.path);
}

fn hasExcludedWorkspaceComponent(path: []const u8) bool {
    var index: usize = 0;
    while (index < path.len) {
        while (index < path.len and path[index] == '/') index += 1;
        const start = index;
        while (index < path.len and path[index] != '/') index += 1;
        const component = path[start..index];
        if (component.len == 0) break;

        // Keep in sync with `loadDirectoryRecursive`.
        if (component[0] == '.') return true;
        if (std.mem.eql(u8, component, "zig-cache")) return true;
        if (std.mem.eql(u8, component, "zig-pkg")) return true;
    }
    return false;
}

test "document declaration capacity sampling" {
    const small = [_]Ast.Node.Tag{.container_field} ** 255;
    try std.testing.expectEqual(0, Handle.DocumentStoreContext.capacitiesFromTags(&small).declarations);

    const ordinary = [_]Ast.Node.Tag{.identifier} ** 4096;
    const ordinary_capacities = Handle.DocumentStoreContext.capacitiesFromTags(&ordinary);
    try std.testing.expectEqual(ordinary.len / 24 + 32, ordinary_capacities.declarations);
    try std.testing.expectEqual(ordinary_capacities.declarations / 2, ordinary_capacities.scopes);

    const dense = [_]Ast.Node.Tag{.container_field} ** 4096;
    try std.testing.expectEqual(dense.len + 32, Handle.DocumentStoreContext.capacitiesFromTags(&dense).declarations);

    // Blocks are the dominant scope source and must be sampled even though
    // they never declare anything.
    const blocks = [_]Ast.Node.Tag{.block} ** 4096;
    const block_capacities = Handle.DocumentStoreContext.capacitiesFromTags(&blocks);
    try std.testing.expectEqual(blocks.len + 32, block_capacities.scopes);
    try std.testing.expect(block_capacities.scopes > block_capacities.declarations);
}

test matchesWorkspaceSymbolFilter {
    const workspaces = [_]Uri.SchemeAndPath{
        .{ .scheme = "file", .path = "/workspace" },
        .{ .scheme = "untitled", .path = "/scratch/" },
    };
    const cases = [_]struct { Uri.SchemeAndPath, bool }{
        .{ .{ .scheme = "file", .path = "/workspace/src/main.zig" }, true },
        .{ .{ .scheme = "FILE", .path = "/workspace/main.zig" }, true },
        .{ .{ .scheme = "untitled", .path = "/scratch/Untitled-1.zig" }, true },
        .{ .{ .scheme = "file", .path = "/workspace/.git/main.zig" }, false },
        .{ .{ .scheme = "file", .path = "/workspace/zig-cache/main.zig" }, false },
        .{ .{ .scheme = "file", .path = "/workspace/zig-pkg/main.zig" }, false },
        .{ .{ .scheme = "file", .path = "/workspace///src//main.zig/" }, true },
        .{ .{ .scheme = "file", .path = "/workspace/src/.hidden/main.zig" }, false },
        .{ .{ .scheme = "file", .path = "/workspace/src/zig-cache-other/main.zig" }, true },
        .{ .{ .scheme = "file", .path = "/workspace/src/zig-pkg-other/main.zig" }, true },
        .{ .{ .scheme = "file", .path = "/other/main.zig" }, false },
        .{ .{ .scheme = "http", .path = "/workspace/main.zig" }, false },
        // Preserve the existing byte-prefix workspace matching semantics.
        .{ .{ .scheme = "file", .path = "/workspace-other/main.zig" }, true },
    };

    for (cases) |case| {
        try std.testing.expectEqual(case[1], matchesWorkspaceSymbolFilter(case[0], &workspaces));
    }
    try std.testing.expect(!matchesWorkspaceSymbolFilter(
        .{ .scheme = "file", .path = "/workspace/main.zig" },
        &.{},
    ));
}

const progress_token = "buildProgressToken";

fn sendMessageToClient(
    io: std.Io,
    allocator: std.mem.Allocator,
    transport: *lsp.Transport,
    message: anytype,
) !void {
    const json_message = try response_buffer.stringifyAlloc(
        allocator,
        message,
        .{ .emit_null_optional_fields = false },
    );
    defer allocator.free(json_message);

    try transport.writeJsonMessageUncancelable(io, json_message);
}

fn notifyBuildStart(self: *DocumentStore) void {
    if (!self.lsp_capabilities.supports_work_done_progress) return;

    const transport = self.transport orelse return;

    // Atomicity note: We do not actually care about memory surrounding the
    // counter, we only care about the counter itself. We only need to ensure
    // we aren't double entering/exiting
    const prev = self.builds_in_progress.fetchAdd(1, .monotonic);
    if (prev != 0) return;

    sendMessageToClient(self.io, self.allocator, transport, .{
        .jsonrpc = "2.0",
        .id = "progress",
        .method = "window/workDoneProgress/create",
        .params = lsp.types.window.work_done_progress.CreateParams{
            .token = .{ .string = progress_token },
        },
    }) catch |err| switch (err) {
        error.Canceled => comptime unreachable,
        else => |e| {
            log.err("Failed to send create work message: {}", .{e});
            return;
        },
    };

    sendMessageToClient(self.io, self.allocator, transport, .{
        .jsonrpc = "2.0",
        .method = "$/progress",
        .params = .{
            .token = progress_token,
            .value = lsp.types.window.work_done_progress.Begin{
                .title = "Loading build configuration",
            },
        },
    }) catch |err| switch (err) {
        error.Canceled => comptime unreachable,
        else => |e| {
            log.err("Failed to send progress start message: {}", .{e});
            return;
        },
    };
}

const EndStatus = enum { success, failed };

fn notifyBuildEnd(self: *DocumentStore, status: EndStatus) void {
    if (!self.lsp_capabilities.supports_work_done_progress) return;

    const transport = self.transport orelse return;

    // Atomicity note: We do not actually care about memory surrounding the
    // counter, we only care about the counter itself. We only need to ensure
    // we aren't double entering/exiting
    const prev = self.builds_in_progress.fetchSub(1, .monotonic);
    if (prev != 1) return;

    const message = switch (status) {
        .failed => "Failed",
        .success => "Success",
    };

    sendMessageToClient(self.io, self.allocator, transport, .{
        .jsonrpc = "2.0",
        .method = "$/progress",
        .params = .{
            .token = progress_token,
            .value = lsp.types.window.work_done_progress.End{
                .message = message,
            },
        },
    }) catch |err| switch (err) {
        error.Canceled => comptime unreachable,
        else => |e| {
            log.err("Failed to send progress end message: {}", .{e});
            return;
        },
    };
}

fn invalidateBuildFileWorker(self: *DocumentStore, build_file: *BuildFile) std.Io.Cancelable!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    {
        try build_file.impl.mutex.lock(self.io);
        defer build_file.impl.mutex.unlock(self.io);

        switch (build_file.impl.build_runner_state) {
            .idle => build_file.impl.build_runner_state = .running,
            .running => {
                build_file.impl.build_runner_state = .running_but_already_invalidated;
                return;
            },
            .running_but_already_invalidated => return,
        }
    }
    defer build_file.impl.initial_config_ready.set(self.io);

    self.notifyBuildStart();

    while (true) {
        build_file.impl.version += 1;
        self.bumpAnalysisGeneration();
        const new_version = build_file.impl.version;

        const build_config = loadBuildConfiguration(self, build_file.uri, new_version) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => |e| {
                if (e != error.RunFailed) { // already logged
                    log.err("Failed to load build configuration for {s} (error: {})", .{ build_file.uri.raw, e });
                }
                self.notifyBuildEnd(.failed);
                build_file.impl.mutex.lockUncancelable(self.io);
                defer build_file.impl.mutex.unlock(self.io);
                build_file.impl.build_runner_state = .idle;
                return;
            },
        };

        build_file.impl.mutex.lockUncancelable(self.io);
        switch (build_file.impl.build_runner_state) {
            .idle => unreachable,
            .running => {
                var old_config = build_file.impl.config;
                build_file.impl.config = build_config;
                build_file.impl.build_runner_state = .idle;
                build_file.impl.mutex.unlock(self.io);

                if (old_config) |*config| config.deinit();
                self.notifyBuildEnd(.success);
                break;
            },
            .running_but_already_invalidated => {
                build_file.impl.build_runner_state = .running;
                build_file.impl.mutex.unlock(self.io);

                build_config.deinit();
                continue;
            },
        }
    }

    if (self.transport) |transport| {
        if (self.lsp_capabilities.supports_semantic_tokens_refresh) {
            sendMessageToClient(
                self.io,
                self.allocator,
                transport,
                lsp.TypedJsonRPCRequest(?void){
                    .id = .{ .string = "semantic_tokens_refresh" },
                    .method = "workspace/semanticTokens/refresh",
                    .params = @as(?void, null),
                },
            ) catch |err| switch (err) {
                error.Canceled => comptime unreachable,
                else => {},
            };
        }
        if (self.lsp_capabilities.supports_inlay_hints_refresh) {
            sendMessageToClient(
                self.io,
                self.allocator,
                transport,
                lsp.TypedJsonRPCRequest(?void){
                    .id = .{ .string = "inlay_hints_refresh" },
                    .method = "workspace/inlayHint/refresh",
                    .params = @as(?void, null),
                },
            ) catch |err| switch (err) {
                error.Canceled => comptime unreachable,
                else => {},
            };
        }
    }
}

pub fn isBuildFile(uri: Uri) bool {
    return std.mem.endsWith(u8, uri.raw, "/build.zig");
}

pub fn isBuiltinFile(uri: Uri) bool {
    return std.mem.endsWith(u8, uri.raw, "/builtin.zig");
}

pub fn isInStd(uri: Uri) bool {
    // TODO: Better logic for detecting std or subdirectories?
    return std.mem.find(u8, uri.raw, "/std/") != null;
}

/// looks for a `zls.build.json` file in the build file directory
/// has to be freed with `json_compat.parseFree`
fn loadBuildAssociatedConfiguration(io: std.Io, allocator: std.mem.Allocator, build_file: BuildFile) !std.json.Parsed(BuildAssociatedConfig) {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const build_file_path = try build_file.uri.toFsPath(allocator);
    defer allocator.free(build_file_path);
    const config_file_path = try std.Io.Dir.path.resolve(allocator, &.{ build_file_path, "..", "zls.build.json" });
    defer allocator.free(config_file_path);

    const file_buf = try std.Io.Dir.cwd().readFileAlloc(
        io,
        config_file_path,
        allocator,
        .limited(16 * 1024 * 1024),
    );
    defer allocator.free(file_buf);

    return try std.json.parseFromSlice(
        BuildAssociatedConfig,
        allocator,
        file_buf,
        .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
    );
}

fn prepareBuildRunnerArgs(self: *DocumentStore, build_file_uri: Uri) error{OutOfMemory}![][]const u8 {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const base_args = &[_][]const u8{
        self.config.zig_exe_path.?,
        "build",
        "--build-runner",
        self.config.build_runner_path.?,
        "--zig-lib-dir",
        self.config.zig_lib_dir.?.path orelse ".",
    };

    var args: std.ArrayList([]const u8) = try .initCapacity(self.allocator, base_args.len);
    errdefer {
        for (args.items) |arg| self.allocator.free(arg);
        args.deinit(self.allocator);
    }

    for (base_args) |arg| {
        args.appendAssumeCapacity(try self.allocator.dupe(u8, arg));
    }

    if (self.getBuildFile(build_file_uri)) |build_file| blk: {
        const build_config = build_file.build_associated_config orelse break :blk;
        const build_options = build_config.value.build_options orelse break :blk;

        try args.ensureUnusedCapacity(self.allocator, build_options.len);
        for (build_options) |option| {
            args.appendAssumeCapacity(try option.formatParam(self.allocator));
        }
    }

    return try args.toOwnedSlice(self.allocator);
}

/// Runs the build.zig and extracts include directories and packages
fn loadBuildConfiguration(self: *DocumentStore, build_file_uri: Uri, build_file_version: u32) !std.json.Parsed(BuildConfig) {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    std.debug.assert(self.config.zig_exe_path != null);
    std.debug.assert(self.config.build_runner_path != null);
    std.debug.assert(self.config.global_cache_dir != null);
    std.debug.assert(self.config.zig_lib_dir != null);

    const build_file_path = try build_file_uri.toFsPath(self.allocator);
    defer self.allocator.free(build_file_path);

    const cwd = std.Io.Dir.path.dirname(build_file_path).?;

    const args = try self.prepareBuildRunnerArgs(build_file_uri);
    defer {
        for (args) |arg| self.allocator.free(arg);
        self.allocator.free(args);
    }

    const zig_run_result = blk: {
        const tracy_zone2 = tracy.trace(@src());
        defer tracy_zone2.end();
        break :blk try std.process.run(
            self.allocator,
            self.io,
            .{
                .argv = args,
                .cwd = .{ .path = cwd },
                .stderr_limit = .limited(16 * 1024 * 1024),
                .stdout_limit = .limited(16 * 1024 * 1024),
            },
        );
    };
    defer self.allocator.free(zig_run_result.stdout);
    defer self.allocator.free(zig_run_result.stderr);

    const is_ok = switch (zig_run_result.term) {
        .exited => |exit_code| exit_code == 0,
        else => false,
    };

    const diagnostic_tag: DiagnosticsCollection.Tag = tag: {
        var hasher: std.hash.Wyhash = .init(47); // Chosen by the following prompt: Pwease give a wandom nyumbew
        hasher.update(build_file_uri.raw);
        break :tag @enumFromInt(@as(u32, @truncate(hasher.final())));
    };

    if (!is_ok) {
        const joined = try std.mem.join(self.allocator, " ", args);
        defer self.allocator.free(joined);

        log.err(
            "Failed to execute build runner to collect build configuration, command:\ncd {s};{s}\nError: {s}",
            .{ cwd, joined, zig_run_result.stderr },
        );

        var error_bundle = try @import("features/diagnostics.zig").getErrorBundleFromStderr(
            self.allocator,
            zig_run_result.stderr,
            false,
            .{ .dynamic = .{ .document_store = self, .base_path = cwd } },
        );
        defer error_bundle.deinit(self.allocator);

        try self.diagnostics_collection.pushErrorBundle(diagnostic_tag, build_file_version, cwd, error_bundle);
        try self.diagnostics_collection.publishDiagnostics();
        return error.RunFailed;
    } else {
        try self.diagnostics_collection.pushErrorBundle(diagnostic_tag, build_file_version, null, .empty);
        try self.diagnostics_collection.publishDiagnostics();
    }

    const parse_options: std.json.ParseOptions = .{
        // We ignore unknown fields so people can roll
        // their own build runners in libraries with
        // the only requirement being general adherence
        // to the BuildConfig type
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    };

    return std.json.parseFromSlice(
        BuildConfig,
        self.allocator,
        zig_run_result.stdout,
        parse_options,
    ) catch return error.InvalidBuildConfig;
}

/// Checks if the build.zig file is accessible in dir.
fn buildDotZigExists(io: std.Io, dir_path: []const u8) std.Io.Cancelable!bool {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    defer dir.close(io);
    dir.access(io, "build.zig", .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    return true;
}

/// Walk down the tree towards the uri. When we hit `build.zig` files
/// add them to the list of potential build files.
/// `build.zig` files higher in the filesystem have precedence.
/// See `Handle.getAssociatedBuildFile`.
/// Caller owns returned memory.
fn collectPotentialBuildFiles(self: *DocumentStore, uri: Uri) error{ Canceled, OutOfMemory }![]*BuildFile {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (isInStd(uri)) return &.{};

    var potential_build_files: std.ArrayList(*BuildFile) = .empty;
    errdefer potential_build_files.deinit(self.allocator);

    const path = uri.toFsPath(self.allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedScheme => return &.{},
    };
    defer self.allocator.free(path);

    // Zig's filesystem API does not handle `OBJECT_PATH_INVALID` being returned when dealing with invalid UNC paths on Windows.
    // https://github.com/ziglang/zig/issues/15607
    const root_end_index: usize = root_end_index: {
        if (builtin.target.os.tag != .windows) break :root_end_index 0;
        const component_iterator = std.Io.Dir.path.componentIterator(path);
        break :root_end_index component_iterator.root_end_index;
    };

    var current_path: []const u8 = path;
    while (std.Io.Dir.path.dirname(current_path)) |potential_root_path| : (current_path = potential_root_path) {
        if (potential_root_path.len < root_end_index) break;
        if (!try buildDotZigExists(self.io, potential_root_path)) continue;

        const build_path = try std.Io.Dir.path.join(self.allocator, &.{ potential_root_path, "build.zig" });
        defer self.allocator.free(build_path);

        try potential_build_files.ensureUnusedCapacity(self.allocator, 1);

        const build_file_uri: Uri = try .fromPath(self.allocator, build_path);
        defer build_file_uri.deinit(self.allocator);

        const build_file = try self.getOrLoadBuildFile(build_file_uri);
        potential_build_files.appendAssumeCapacity(build_file);
    }
    // The potential build files that come first should have higher priority.
    //
    // `build.zig` files that are higher up in the filesystem are more likely
    // to be the `build.zig` of the entire project/package instead of just a
    // sub-project/package.
    std.mem.reverse(*BuildFile, potential_build_files.items);

    return try potential_build_files.toOwnedSlice(self.allocator);
}

fn createBuildFile(self: *DocumentStore, uri: Uri) error{ Canceled, OutOfMemory }!BuildFile {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    var build_file: BuildFile = .{
        .uri = try uri.dupe(self.allocator),
    };

    errdefer build_file.deinit(self.allocator);

    if (loadBuildAssociatedConfiguration(self.io, self.allocator, build_file)) |cfg| {
        build_file.build_associated_config = cfg;

        if (cfg.value.relative_builtin_path) |relative_builtin_path| blk: {
            const build_file_path = build_file.uri.toFsPath(self.allocator) catch break :blk;
            const absolute_builtin_path = try std.Io.Dir.path.resolve(self.allocator, &.{ build_file_path, "..", relative_builtin_path });
            defer self.allocator.free(absolute_builtin_path);
            build_file.builtin_uri = try .fromPath(self.allocator, absolute_builtin_path);
        }
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.FileNotFound => {},
        else => {
            log.debug("Failed to load config associated with build file {s} (error: {})", .{ build_file.uri.raw, err });
        },
    }

    log.info("Loaded build file '{s}'", .{build_file.uri.raw});

    return build_file;
}

const FileSource = union(enum) {
    text: [:0]const u8,
    /// Must satisfy `uri.isFileScheme()`.
    uri,
};

const CreateAndStoreOptions = struct {
    lsp_synced: bool,
    override: bool,
    load_build_file_behaviour: enum { load_but_dont_update, only_update, never },
};

comptime {
    if (builtin.is_test) _ = @import("document_loading_tests.zig").Tests(DocumentStore, Handle.Future);
}

/// **Thread safe** takes an exclusive lock
fn createAndStoreDocument(
    store: *DocumentStore,
    uri: Uri,
    /// Takes ownership.
    /// `file_source == .text` implies `options.lsp_synced == true`.
    file_source: FileSource,
    options: CreateAndStoreOptions,
) ReadFileError!*Handle {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    std.debug.assert(!(options.lsp_synced and !options.override));
    std.debug.assert(!(options.lsp_synced and file_source == .uri));

    switch (file_source) {
        .text => {},
        .uri => std.debug.assert(uri.isFileScheme()),
    }
    errdefer switch (file_source) {
        .text => |text| store.allocator.free(text),
        .uri => {},
    };

    if (supports_build_system and options.lsp_synced and isBuildFile(uri) and !isInStd(uri)) {
        switch (options.load_build_file_behaviour) {
            .load_but_dont_update => {
                _ = try store.getOrLoadBuildFile(uri);
            },
            .only_update => {
                store.invalidateBuildFile(uri);
            },
            .never => {},
        }
    }

    const handle_future: *Handle.Future = handle_future: {
        try store.mutex.lock(store.io);
        defer store.mutex.unlock(store.io);

        var gop = try store.handles.getOrPut(store.allocator, uri);

        var previous_err: ?ReadFileError = null;
        if (gop.found_existing) {
            const existing_future = gop.value_ptr.*;
            // A concurrent loader needs this mutex to invalidate handle
            // caches. Awaiting it while locked would deadlock both requests.
            store.mutex.unlock(store.io);
            const loaded = existing_future.await(store.io);
            store.mutex.lockUncancelable(store.io);
            // Other loaders may have grown the map while the lock was released.
            // Handle removal and replacement require serialized callers.
            gop = try store.handles.getOrPut(store.allocator, uri);
            if (loaded) |old_handle| {
                if (!options.override) return old_handle;
                gop.value_ptr.*.event.reset();
                old_handle.lsp_synced = options.lsp_synced;
                break :handle_future gop.value_ptr.*;
            } else |err| {
                const retry = switch (err) {
                    error.Canceled => true,
                    else => file_source == .text,
                };
                if (options.override and !retry) return err;
                previous_err = err;
            }
        } else {
            errdefer store.handles.swapRemoveAt(gop.index);

            gop.key_ptr.* = try uri.dupe(store.allocator);
            errdefer gop.key_ptr.*.deinit(store.allocator);

            gop.value_ptr.* = try store.allocator.create(Handle.Future);
            errdefer store.allocator.destroy(gop.value_ptr.*);
        }
        gop.value_ptr.*.* = .{
            .event = .unset,
            .handle = .{
                .uri = gop.key_ptr.*,
                .creation_id = store.next_handle_id.fetchAdd(1, .monotonic) + 1,
                .tree = undefined,
                .file_imports = &.{},
                .cimports = .empty,
                .lsp_synced = options.lsp_synced,
                .impl = .{
                    .store = store,
                    .has_tree_and_source = false,
                    .analysis_arena = .none,
                },
            },
            .err = previous_err,
        };
        break :handle_future gop.value_ptr.*;
    };
    defer handle_future.event.set(store.io);
    errdefer |err| {
        const should_log = err != error.Canceled and err != error.FileNotFound;
        if (should_log) log.err("failed to read document '{s}': {}", .{ uri.raw, err });
        handle_future.handle = undefined;
        handle_future.err = err;
    }

    const text: [:0]const u8 = switch (file_source) {
        .text => |text| text,
        .uri => try store.readFile(uri),
    };

    var old_handle: Handle = .dead;
    try Handle.refresh(
        &handle_future.handle,
        &old_handle,
        text,
        store.allocator,
        if (useDocumentAnalysisArena(text.len)) store.document_arena_backing_allocator else null,
    );
    old_handle.deinit(store.allocator);
    // Any document change invalidates analysis results keyed by generation.
    store.bumpAnalysisGeneration();

    handle_future.err = null;
    return &handle_future.handle;
}

pub const CImportHasher = std.crypto.auth.siphash.SipHash128(1, 3);
pub const CImportHash = [CImportHasher.mac_length]u8;

pub const CImportHandle = struct {
    /// the `@cImport` node
    node: Ast.Node.Index,
    /// hash of c source file
    hash: CImportHash,
    /// c source file
    source: []const u8,
};

test "import builtin matching avoids prefix collisions" {
    const cases = [_]struct { [:0]const u8, Handle.ImportBuiltinKind }{
        .{ "@import(\"x.zig\")", .import },
        .{ "@import (\"x.zig\")", .import },
        .{ "@import/* comment */(\"x.zig\")", .import },
        .{ "@cImport({})", .c_import },
        .{ "@cImport ({})", .c_import },
        .{ "@imported()", .other },
        .{ "@import_()", .other },
        .{ "@cImporter()", .other },
        .{ "@as(u8, 1)", .other },
    };

    for (cases) |case| {
        try std.testing.expectEqual(case[1], Handle.importBuiltinKind(case[0], 0));
    }
}

test "file imports and cimports are finalized to exact capacity" {
    const Test = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var file_imports: std.ArrayList(Uri) = .empty;
            defer {
                for (file_imports.items) |uri| uri.deinit(allocator);
                file_imports.deinit(allocator);
            }
            try file_imports.ensureTotalCapacity(allocator, 32);
            try file_imports.append(allocator, try .parse(allocator, "file:///first.zig"));
            try file_imports.append(allocator, try .parse(allocator, "file:///second.zig"));

            var cimports: std.MultiArrayList(CImportHandle) = .empty;
            defer cimports.deinit(allocator);
            try cimports.ensureTotalCapacity(allocator, 32);
            try cimports.append(allocator, .{
                .node = @enumFromInt(1),
                .hash = @splat(1),
                .source = "#include <one.h>",
            });
            try cimports.append(allocator, .{
                .node = @enumFromInt(2),
                .hash = @splat(2),
                .source = "#include <two.h>",
            });

            const owned_file_imports = try Handle.finalizeImports(
                allocator,
                &file_imports,
                &cimports,
            );
            defer {
                for (owned_file_imports) |uri| uri.deinit(allocator);
                allocator.free(owned_file_imports);
            }

            try std.testing.expectEqual(@as(usize, 0), file_imports.capacity);
            try std.testing.expectEqual(@as(usize, 2), owned_file_imports.len);
            try std.testing.expectEqualStrings("file:///first.zig", owned_file_imports[0].raw);
            try std.testing.expectEqualStrings("file:///second.zig", owned_file_imports[1].raw);

            try std.testing.expectEqual(cimports.len, cimports.capacity);
            try std.testing.expectEqual(@as(usize, 2), cimports.len);
            try std.testing.expectEqual(@as(Ast.Node.Index, @enumFromInt(1)), cimports.items(.node)[0]);
            try std.testing.expectEqual(@as(Ast.Node.Index, @enumFromInt(2)), cimports.items(.node)[1]);
            try std.testing.expectEqualSlices(u8, &@as(CImportHash, @splat(1)), &cimports.items(.hash)[0]);
            try std.testing.expectEqualSlices(u8, &@as(CImportHash, @splat(2)), &cimports.items(.hash)[1]);
            try std.testing.expectEqualStrings("#include <one.h>", cimports.items(.source)[0]);
            try std.testing.expectEqualStrings("#include <two.h>", cimports.items(.source)[1]);
        }
    };

    try Test.run(std.testing.allocator);
    // Exhaustive allocation-failure injection is not used here: the std
    // ArenaAllocator's `reset` may preheat the retained node with an
    // allocation and swallow the failure. Refresh's OOM paths are covered by
    // the import-metadata test below.
}

test "Handle.refresh reuses the spare analysis arena" {
    const source = "const value = 1;\n";

    const Test = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const uri = try Uri.parse(allocator, "file:///project/main.zig");
            defer uri.deinit(allocator);

            var handle: Handle = .{
                .uri = uri,
                .tree = undefined,
                .file_imports = &.{},
                .cimports = .empty,
                .lsp_synced = false,
                .impl = .{
                    .store = undefined,
                    .has_tree_and_source = false,
                },
            };
            defer handle.deinit(allocator);

            var old_handle: Handle = .dead;
            var old_live = false;
            defer if (old_live) old_handle.deinit(allocator);

            var first_arena: ?AnalysisArena = null;
            for (0..4) |edit| {
                const text = try std.fmt.allocPrintSentinel(allocator, "{s} edit{d} = 0;\n{s}", .{ if (edit % 2 == 0) "const" else "var", edit, source }, 0);
                var text_owned_by_handle = false;
                defer if (!text_owned_by_handle) allocator.free(text);
                try Handle.refresh(&handle, &old_handle, text, allocator, allocator);
                text_owned_by_handle = true;
                old_live = true;
                try std.testing.expect(handle.impl.analysis_arena.isActive());

                if (edit == 0) {
                    first_arena = handle.impl.analysis_arena;
                    try std.testing.expect(!handle.impl.spare_analysis_arena.isActive());
                } else if (edit == 1) {
                    // The first arena is retired into the spare.
                    try std.testing.expect(!AnalysisArena.sameStorage(handle.impl.analysis_arena, first_arena.?));
                    try std.testing.expect(AnalysisArena.sameStorage(handle.impl.spare_analysis_arena, first_arena.?));
                } else {
                    // From here the two arenas alternate between the current
                    // tree and the spare.
                    const current_is_first = AnalysisArena.sameStorage(handle.impl.analysis_arena, first_arena.?);
                    const spare_is_first = AnalysisArena.sameStorage(handle.impl.spare_analysis_arena, first_arena.?);
                    try std.testing.expect(current_is_first != spare_is_first);
                }

                // The tree stays readable through the reused arena.
                try std.testing.expectEqualStrings(text, handle.tree.source);

                old_handle.deinit(allocator);
                old_live = false;
                old_handle = .dead;
            }
        }
    };

    try Test.run(std.testing.allocator);
    // Exhaustive allocation-failure injection is not used here: the std
    // ArenaAllocator's `reset` may preheat the retained node with an
    // allocation and swallow the failure. Refresh's OOM paths are covered by
    // the import-metadata test below.
}

test "trivia-only refresh reuses the tree and document scope" {
    const allocator = std.testing.allocator;
    const source = "const dep = @import(\"other.zig\");\n// comment\n/// doc\nconst value = 1;\n";
    const appended = source ++ "// appended\n";
    const mid_comment = "const dep = @import(\"other.zig\");\n// edited comment\n/// doc\nconst value = 1;\n";
    const spaced = "const dep = @import(\"other.zig\");\n\n// edited comment\n/// doc\nconst value = 1;\n";
    const injected = "const dep = @import(\"other.zig\");\n// edited\nconst injected = 2;\n/// doc\nconst value = 1;\n";
    const doc_edit = "const dep = @import(\"other.zig\");\n// edited\nconst injected = 2;\n/// docs\nconst value = 1;\n";
    const doc_tag_change = "const dep = @import(\"other.zig\");\n// edited\nconst injected = 2;\n// docs\nconst value = 1;\n";
    const import_edit = "const dep = @import(\"other2.zig\");\n// edited\nconst injected = 2;\n// docs\nconst value = 1;\n";
    const changed = "// header\n" ++ import_edit;

    const Check = struct {
        fn treeMatchesParse(handle: *Handle, expected_source: [:0]const u8, alloc: std.mem.Allocator) !void {
            var fresh = try Ast.parse(alloc, expected_source, .zig);
            defer fresh.deinit(alloc);
            try std.testing.expectEqual(fresh.tokens.len, handle.tree.tokens.len);
            try std.testing.expectEqual(fresh.nodes.len, handle.tree.nodes.len);
            for (fresh.tokens.items(.tag), handle.tree.tokens.items(.tag)) |expected, actual| {
                try std.testing.expectEqual(expected, actual);
            }
            for (fresh.tokens.items(.start), handle.tree.tokens.items(.start)) |expected, actual| {
                try std.testing.expectEqual(expected, actual);
            }
        }

        fn findsValue(handle: *Handle, name: []const u8) !void {
            const scope = try handle.getDocumentScope();
            try std.testing.expect(scope.getScopeDeclaration(.{
                .scope = .root,
                .name = name,
                .kind = .other,
            }) != .none);
        }
    };

    for ([_]?std.mem.Allocator{ null, allocator }) |arena_backing| {
        var diagnostics: DiagnosticsCollection = .{ .io = std.testing.io, .allocator = allocator };
        defer diagnostics.deinit();
        var environ_map: std.process.Environ.Map = .init(allocator);
        defer environ_map.deinit();
        var store: DocumentStore = .{
            .io = std.testing.io,
            .allocator = allocator,
            .config = .{
                .environ_map = &environ_map,
                .zig_exe_path = null,
                .zig_lib_dir = null,
                .build_runner_path = null,
                .builtin_path = null,
                .global_cache_dir = null,
                .wasi_preopens = {},
            },
            .diagnostics_collection = &diagnostics,
        };
        defer store.deinit();

        var handle: Handle = .{
            .uri = try Uri.parse(allocator, "file:///project/main.zig"),
            .tree = undefined,
            .file_imports = &.{},
            .cimports = .empty,
            .lsp_synced = false,
            .impl = .{
                .store = &store,
                .has_tree_and_source = false,
            },
        };
        defer handle.deinit(allocator);
        defer handle.uri.deinit(allocator);
        var old_handle: Handle = .dead;
        var old_live = false;
        defer if (old_live) old_handle.deinit(allocator);

        try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, source, 0), allocator, arena_backing);
        old_live = true;
        const first_tokens = handle.tree.tokens;
        const first_nodes = handle.tree.nodes;
        const first_arena = handle.impl.analysis_arena;
        try std.testing.expectEqual(@as(usize, 1), handle.file_imports.len);
        const first_import = handle.file_imports[0].raw;
        try Check.findsValue(&handle, "value");

        // Appending trivia reuses the token and node arrays, the imports, and
        // the built scope.
        try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, appended, 0), allocator, arena_backing);
        try std.testing.expectEqual(first_tokens.ptrs[0], handle.tree.tokens.ptrs[0]);
        try std.testing.expectEqual(first_nodes.ptrs[0], handle.tree.nodes.ptrs[0]);
        try std.testing.expectEqual(@as(usize, 1), handle.file_imports.len);
        try std.testing.expectEqualStrings(first_import, handle.file_imports[0].raw);
        if (arena_backing != null) {
            try std.testing.expect(AnalysisArena.sameStorage(handle.impl.analysis_arena, first_arena));
        }
        try Check.treeMatchesParse(&handle, appended, allocator);
        try Check.findsValue(&handle, "value");
        old_handle.deinit(allocator);
        old_live = false;
        old_handle = .dead;

        // Removing the appended trivia also reuses the tree and scope.
        try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, source, 0), allocator, arena_backing);
        old_live = true;
        try std.testing.expectEqual(first_tokens.ptrs[0], handle.tree.tokens.ptrs[0]);
        try std.testing.expectEqual(first_nodes.ptrs[0], handle.tree.nodes.ptrs[0]);
        try Check.treeMatchesParse(&handle, source, allocator);
        try Check.findsValue(&handle, "value");
        old_handle.deinit(allocator);
        old_live = false;
        old_handle = .dead;

        // Editing inside a line comment shifts the following tokens in place.
        try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, mid_comment, 0), allocator, arena_backing);
        old_live = true;
        try std.testing.expectEqual(first_tokens.ptrs[0], handle.tree.tokens.ptrs[0]);
        try std.testing.expectEqual(first_nodes.ptrs[0], handle.tree.nodes.ptrs[0]);
        try Check.treeMatchesParse(&handle, mid_comment, allocator);
        try Check.findsValue(&handle, "value");
        old_handle.deinit(allocator);
        old_live = false;
        old_handle = .dead;

        // Inserting whitespace before the comment is also trivia-only.
        try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, spaced, 0), allocator, arena_backing);
        old_live = true;
        try std.testing.expectEqual(first_tokens.ptrs[0], handle.tree.tokens.ptrs[0]);
        try Check.treeMatchesParse(&handle, spaced, allocator);
        try Check.findsValue(&handle, "value");
        old_handle.deinit(allocator);
        old_live = false;
        old_handle = .dead;

        // Inserting code into the comment gap creates tokens and parses.
        try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, injected, 0), allocator, arena_backing);
        old_live = true;
        try std.testing.expect(handle.tree.tokens.ptrs[0] != first_tokens.ptrs[0]);
        if (arena_backing != null) {
            try std.testing.expect(!AnalysisArena.sameStorage(handle.impl.analysis_arena, first_arena));
        }
        try Check.treeMatchesParse(&handle, injected, allocator);
        try Check.findsValue(&handle, "value");
        try Check.findsValue(&handle, "injected");
        old_handle.deinit(allocator);
        old_live = false;
        old_handle = .dead;

        const injected_tokens = handle.tree.tokens;

        // Editing a doc comment's text keeps its token and shifts the rest.
        try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, doc_edit, 0), allocator, arena_backing);
        old_live = true;
        try std.testing.expectEqual(injected_tokens.ptrs[0], handle.tree.tokens.ptrs[0]);
        try Check.treeMatchesParse(&handle, doc_edit, allocator);
        try Check.findsValue(&handle, "value");
        old_handle.deinit(allocator);
        old_live = false;
        old_handle = .dead;

        // Turning a doc comment into a plain comment removes a token and parses.
        try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, doc_tag_change, 0), allocator, arena_backing);
        old_live = true;
        try std.testing.expect(handle.tree.tokens.ptrs[0] != injected_tokens.ptrs[0]);
        try Check.treeMatchesParse(&handle, doc_tag_change, allocator);
        try Check.findsValue(&handle, "value");
        old_handle.deinit(allocator);
        old_live = false;
        old_handle = .dead;

        // Editing a string literal keeps the tree and recollects imports.
        const tag_tokens = handle.tree.tokens;
        try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, import_edit, 0), allocator, arena_backing);
        old_live = true;
        try std.testing.expectEqual(tag_tokens.ptrs[0], handle.tree.tokens.ptrs[0]);
        try std.testing.expectEqual(@as(usize, 1), handle.file_imports.len);
        try std.testing.expect(std.mem.endsWith(u8, handle.file_imports[0].raw, "other2.zig"));
        try Check.treeMatchesParse(&handle, import_edit, allocator);
        try Check.findsValue(&handle, "value");
        old_handle.deinit(allocator);
        old_live = false;
        old_handle = .dead;

        // A structural edit parses a new tree and releases the reused buffers.
        try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, changed, 0), allocator, arena_backing);
        old_live = true;
        try Check.treeMatchesParse(&handle, changed, allocator);
        try Check.findsValue(&handle, "value");
        old_handle.deinit(allocator);
        old_live = false;
    }
}

test "patchLineStarts matches a rebuilt line index" {
    const allocator = std.testing.allocator;

    const Check = struct {
        fn patchCheck(alloc: std.mem.Allocator, old: []const u8, new: []const u8) !void {
            const max_prefix = @min(old.len, new.len);
            const prefix = Handle.commonPrefixLen(old, new, max_prefix);
            const suffix = Handle.commonSuffixLen(old, new, max_prefix - prefix);
            const old_end = old.len - suffix;
            const delta: i64 = @as(i64, @intCast(new.len)) - @as(i64, @intCast(old.len));

            var index: Handle.LineIndex = .{ .value = try offsets.lineStarts(alloc, old) };
            index.capacity = index.value.?.len;
            defer index.deinit(alloc);
            try Handle.patchLineStarts(alloc, &index, prefix, old_end, delta, new);

            const expected = try offsets.lineStarts(alloc, new);
            defer alloc.free(expected);
            try std.testing.expectEqualSlices(usize, expected, index.value.?);
        }
    };

    const cases = [_][2][]const u8{
        .{ "a\nb\nc", "a\nb\nc\nd" },
        .{ "a\nb\nc", "a\nb\nc\n" },
        .{ "a\nb\nc\n", "a\nb\nc" },
        .{ "a\nb\nc", "a\nxb\nc" },
        .{ "a\nb\nc", "a\n\nb\nc" },
        .{ "a\nb\nc", "a\nbc" },
        .{ "a\nb\nc", "ab\nc" },
        .{ "a\nb", "a\nx\ny\nb" },
        .{ "a\nx\ny\nb", "a\nb" },
        .{ "", "a\n" },
        .{ "a\n", "" },
        .{ "\n\n\n", "\n" },
        .{ "abc", "abc" },
        .{ "one\ntwo\nthree\n", "one\ntwo\nTHREE\n" },
        .{ "one\ntwo\nthree\n", "one\nthree\n" },
    };
    for (cases) |case| try Check.patchCheck(allocator, case[0], case[1]);

    // Repeated edits keep patching the same allocation, alternating between
    // growing past the spare capacity and shrinking back into it.
    const sequence = [_][]const u8{ "a\nb\nc\nd", "a\nb\nc", "a\nb\nc\nd", "a\nb\nc\nd\ne", "a\nb\nc\nd" };
    var current: []const u8 = "a\nb\nc";
    var index: Handle.LineIndex = .{ .value = try offsets.lineStarts(allocator, current) };
    index.capacity = index.value.?.len;
    defer index.deinit(allocator);
    for (sequence) |edited| {
        const max_prefix = @min(current.len, edited.len);
        const prefix = Handle.commonPrefixLen(current, edited, max_prefix);
        const suffix = Handle.commonSuffixLen(current, edited, max_prefix - prefix);
        const delta: i64 = @as(i64, @intCast(edited.len)) - @as(i64, @intCast(current.len));
        try Handle.patchLineStarts(allocator, &index, prefix, current.len - suffix, delta, edited);
        const expected = try offsets.lineStarts(allocator, edited);
        defer allocator.free(expected);
        try std.testing.expectEqualSlices(usize, expected, index.value.?);
        current = edited;
    }
}

test "refresh patches the line index in place" {
    const allocator = std.testing.allocator;
    const source = "const dep = @import(\"other.zig\");\n// comment\n/// doc\nconst value = 1;\n";

    const Test = struct {
        fn run(alloc: std.mem.Allocator) !void {
            const uri = try Uri.parse(alloc, "file:///project/main.zig");
            defer uri.deinit(alloc);

            var handle: Handle = .{
                .uri = uri,
                .tree = undefined,
                .file_imports = &.{},
                .cimports = .empty,
                .lsp_synced = false,
                .impl = .{
                    .store = undefined,
                    .has_tree_and_source = false,
                },
            };
            defer handle.deinit(alloc);

            var old_handle: Handle = .dead;
            var old_live = false;
            defer if (old_live) old_handle.deinit(alloc);

            try Handle.refresh(&handle, &old_handle, try alloc.dupeSentinel(u8, source, 0), alloc, null);
            old_handle.deinit(alloc);
            old_handle = .dead;
            handle.line_index.value = try offsets.lineStarts(alloc, handle.tree.source);
            handle.line_index.capacity = handle.line_index.value.?.len;

            const edits = [_][]const u8{
                source ++ "// appended\n",
                "const dep = @import(\"other.zig\");\n\n// comment\n/// doc\nconst value = 1;\n",
                "const dep = @import(\"other.zig\");\n// edited comment\n/// doc\nconst value = 1;\n",
                "const dep = @import(\"other.zig\");\n// comment\n/// doc\nconst value = 2;\n",
                "const dep = @import(\"other.zig\");\nconst extra = 3;\n// comment\n/// doc\nconst value = 1;\n",
            };
            for (edits) |edited| {
                try Handle.refresh(&handle, &old_handle, try alloc.dupeSentinel(u8, edited, 0), alloc, null);
                old_live = true;
                const expected = try offsets.lineStarts(alloc, handle.tree.source);
                defer alloc.free(expected);
                try std.testing.expectEqualSlices(usize, expected, handle.line_index.value.?);
                old_handle.deinit(alloc);
                old_live = false;
                old_handle = .dead;
            }
        }
    };

    try Test.run(allocator);
}

test "identifier reference edits reuse the tree but declaration edits parse" {
    const allocator = std.testing.allocator;
    const source = "const value = 1;\nconst doubled = value + value;\n";
    const reference_edit = "const value = 1;\nconst doubled = value + valu;\n";
    const declaration_edit = "const valu = 1;\nconst doubled = value + value;\n";

    const Check = struct {
        fn treeMatchesParse(handle: *Handle, expected_source: [:0]const u8, alloc: std.mem.Allocator) !void {
            var fresh = try Ast.parse(alloc, expected_source, .zig);
            defer fresh.deinit(alloc);
            try std.testing.expectEqual(fresh.tokens.len, handle.tree.tokens.len);
            try std.testing.expectEqual(fresh.nodes.len, handle.tree.nodes.len);
            for (fresh.tokens.items(.tag), handle.tree.tokens.items(.tag)) |expected, actual| {
                try std.testing.expectEqual(expected, actual);
            }
            for (fresh.tokens.items(.start), handle.tree.tokens.items(.start)) |expected, actual| {
                try std.testing.expectEqual(expected, actual);
            }
            for (fresh.nodes.items(.tag), handle.tree.nodes.items(.tag)) |expected, actual| {
                try std.testing.expectEqual(expected, actual);
            }
        }

        fn finds(handle: *Handle, name: []const u8) !void {
            const scope = try handle.getDocumentScope();
            try std.testing.expect(scope.getScopeDeclaration(.{
                .scope = .root,
                .name = name,
                .kind = .other,
            }) != .none);
        }
    };

    var diagnostics: DiagnosticsCollection = .{ .io = std.testing.io, .allocator = allocator };
    defer diagnostics.deinit();
    var environ_map: std.process.Environ.Map = .init(allocator);
    defer environ_map.deinit();
    var store: DocumentStore = .{
        .io = std.testing.io,
        .allocator = allocator,
        .config = .{
            .environ_map = &environ_map,
            .zig_exe_path = null,
            .zig_lib_dir = null,
            .build_runner_path = null,
            .builtin_path = null,
            .global_cache_dir = null,
            .wasi_preopens = {},
        },
        .diagnostics_collection = &diagnostics,
    };
    defer store.deinit();

    var handle: Handle = .{
        .uri = try Uri.parse(allocator, "file:///project/main.zig"),
        .tree = undefined,
        .file_imports = &.{},
        .cimports = .empty,
        .lsp_synced = false,
        .impl = .{
            .store = &store,
            .has_tree_and_source = false,
        },
    };
    defer handle.deinit(allocator);
    defer handle.uri.deinit(allocator);
    var old_handle: Handle = .dead;
    var old_live = false;
    defer if (old_live) old_handle.deinit(allocator);

    try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, source, 0), allocator, null);
    old_live = true;
    const source_tokens = handle.tree.tokens;
    try Check.finds(&handle, "value");

    // Renaming a reference does not touch declarations, so the tree is reused.
    try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, reference_edit, 0), allocator, null);
    old_live = true;
    try std.testing.expectEqual(source_tokens.ptrs[0], handle.tree.tokens.ptrs[0]);
    try Check.treeMatchesParse(&handle, reference_edit, allocator);
    try Check.finds(&handle, "value");
    old_handle.deinit(allocator);
    old_live = false;
    old_handle = .dead;

    try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, source, 0), allocator, null);
    old_live = true;
    try std.testing.expectEqual(source_tokens.ptrs[0], handle.tree.tokens.ptrs[0]);
    old_handle.deinit(allocator);
    old_live = false;
    old_handle = .dead;

    // Renaming the declaration reuses the tree and re-hashes the lookup map.
    try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, declaration_edit, 0), allocator, null);
    old_live = true;
    try std.testing.expectEqual(source_tokens.ptrs[0], handle.tree.tokens.ptrs[0]);
    try Check.treeMatchesParse(&handle, declaration_edit, allocator);
    try Check.finds(&handle, "valu");
    const scope = try handle.getDocumentScope();
    try std.testing.expect(scope.getScopeDeclaration(.{
        .scope = .root,
        .name = "value",
        .kind = .other,
    }) == .none);
    old_handle.deinit(allocator);
    old_live = false;
    old_handle = .dead;

    // Swapping `const` for `var` keeps the AST and updates the token tag.
    const keyword_edit = "var valu = 1;\nconst doubled = value + value;\n";
    const renamed_tokens = handle.tree.tokens;
    try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, keyword_edit, 0), allocator, null);
    old_live = true;
    try std.testing.expectEqual(renamed_tokens.ptrs[0], handle.tree.tokens.ptrs[0]);
    try std.testing.expectEqual(std.zig.Token.Tag.keyword_var, handle.tree.tokenTag(0));
    try Check.treeMatchesParse(&handle, keyword_edit, allocator);
    try Check.finds(&handle, "valu");
    old_handle.deinit(allocator);
    old_live = false;
}

test "incremental tokenization matches a full parse" {
    const allocator = std.testing.allocator;
    const source = "const value = 1;\nfn add(a: usize) usize { return a + 1; }\n";
    const edits = [_][]const u8{
        "const value = 2;\nfn add(a: usize) usize { return a + 1; }\n",
        "const value = 1;\nfn add(a: usize) usize { return a - 1; }\n",
        "const value = 1;\nfn add(a: usize) usize { return a * 2 + 1; }\n",
        "const value = 1;\nfn add(a: usize) usize { return a + 1; }\nconst other = value;\n",
        "fn add(a: usize) usize { return a + 1; }\n",
        "// header\nconst value = 1;\nfn add(a: usize) usize { return a + 1; }\n",
        "const value = 1;\nfn add(a: usize) usize { return a + 1; }\n// tail\n",
    };

    var diagnostics: DiagnosticsCollection = .{ .io = std.testing.io, .allocator = allocator };
    defer diagnostics.deinit();
    var environ_map: std.process.Environ.Map = .init(allocator);
    defer environ_map.deinit();
    var store: DocumentStore = .{
        .io = std.testing.io,
        .allocator = allocator,
        .config = .{
            .environ_map = &environ_map,
            .zig_exe_path = null,
            .zig_lib_dir = null,
            .build_runner_path = null,
            .builtin_path = null,
            .global_cache_dir = null,
            .wasi_preopens = {},
        },
        .diagnostics_collection = &diagnostics,
    };
    defer store.deinit();

    var handle: Handle = .{
        .uri = try Uri.parse(allocator, "file:///project/main.zig"),
        .tree = undefined,
        .file_imports = &.{},
        .cimports = .empty,
        .lsp_synced = false,
        .impl = .{
            .store = &store,
            .has_tree_and_source = false,
        },
    };
    defer handle.deinit(allocator);
    defer handle.uri.deinit(allocator);
    var old_handle: Handle = .dead;
    var old_live = false;
    defer if (old_live) old_handle.deinit(allocator);

    for (edits) |edited| {
        try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, source, 0), allocator, null);
        old_live = true;
        old_handle.deinit(allocator);
        old_live = false;
        old_handle = .dead;

        try Handle.refresh(&handle, &old_handle, try allocator.dupeSentinel(u8, edited, 0), allocator, null);
        old_live = true;

        const edited_z = try allocator.dupeSentinel(u8, edited, 0);
        defer allocator.free(edited_z);
        var fresh = try Ast.parse(allocator, edited_z, .zig);
        defer fresh.deinit(allocator);
        try std.testing.expectEqual(fresh.errors.len, handle.tree.errors.len);
        try std.testing.expectEqual(fresh.tokens.len, handle.tree.tokens.len);
        try std.testing.expectEqual(fresh.nodes.len, handle.tree.nodes.len);
        for (fresh.tokens.items(.tag), handle.tree.tokens.items(.tag)) |expected, actual| {
            try std.testing.expectEqual(expected, actual);
        }
        for (fresh.tokens.items(.start), handle.tree.tokens.items(.start)) |expected, actual| {
            try std.testing.expectEqual(expected, actual);
        }
        for (fresh.nodes.items(.tag), handle.tree.nodes.items(.tag)) |expected, actual| {
            try std.testing.expectEqual(expected, actual);
        }

        old_handle.deinit(allocator);
        old_live = false;
        old_handle = .dead;
    }
}

test "empty import metadata finalizes without allocations" {
    var file_imports: std.ArrayList(Uri) = .empty;
    var cimports: std.MultiArrayList(CImportHandle) = .empty;

    const owned_file_imports = try Handle.finalizeImports(
        std.testing.failing_allocator,
        &file_imports,
        &cimports,
    );
    defer std.testing.failing_allocator.free(owned_file_imports);

    try std.testing.expectEqual(@as(usize, 0), owned_file_imports.len);
    try std.testing.expectEqual(@as(usize, 0), cimports.capacity);
}

test "Handle.refresh finalizes import metadata and handles allocation failure" {
    const source = "const dependency = @import(\"dependency.zig\");\n" ++
        "const nested = @import(\"nested/second.zig\");\n" ++
        "const c = @cImport({ @cInclude(\"one.h\"); });\n";

    const Test = struct {
        fn run(allocator: std.mem.Allocator, source_text: []const u8, use_arena: bool) !void {
            const uri = try Uri.parse(allocator, "file:///project/main.zig");
            defer uri.deinit(allocator);

            const text = try allocator.dupeSentinel(u8, source_text, 0);
            var text_owned_by_handle = false;
            defer if (!text_owned_by_handle) allocator.free(text);

            var handle: Handle = .{
                .uri = uri,
                .tree = undefined,
                .file_imports = &.{},
                .cimports = .empty,
                .lsp_synced = false,
                .impl = .{
                    .store = undefined,
                    .has_tree_and_source = false,
                },
            };
            defer if (text_owned_by_handle) handle.deinit(allocator);

            var old_handle: Handle = .dead;
            defer old_handle.deinit(allocator);

            try Handle.refresh(&handle, &old_handle, text, allocator, if (use_arena) allocator else null);
            text_owned_by_handle = true;

            try std.testing.expectEqual(@as(usize, 2), handle.file_imports.len);
            try std.testing.expectEqualStrings("file:///project/dependency.zig", handle.file_imports[0].raw);
            try std.testing.expectEqualStrings("file:///project/nested/second.zig", handle.file_imports[1].raw);
            try std.testing.expectEqual(@as(usize, 1), handle.cimports.len);
            try std.testing.expectEqual(handle.cimports.len, handle.cimports.capacity);
            try std.testing.expectEqualStrings("#include <one.h>\n", handle.cimports.items(.source)[0]);
        }
    };

    try Test.run(std.testing.allocator, source, false);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Test.run, .{ source, false });
    try Test.run(std.testing.allocator, source, true);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Test.run, .{ source, true });
}

test "Handle.refresh leaves module imports out of file metadata" {
    const source = "const std = @import(\"std\");\n" ++
        "const builtin = @import(\"builtin\");\n" ++
        "const root = @import(\"root\");\n";
    const allocator = std.testing.allocator;
    const uri = try Uri.parse(allocator, "file:///project/main.zig");
    defer uri.deinit(allocator);

    const text = try allocator.dupeSentinel(u8, source, 0);
    var handle: Handle = .{
        .uri = uri,
        .tree = undefined,
        .file_imports = &.{},
        .cimports = .empty,
        .lsp_synced = false,
        .impl = .{
            .store = undefined,
            .has_tree_and_source = false,
        },
    };
    defer handle.deinit(allocator);
    var old_handle: Handle = .dead;
    defer old_handle.deinit(allocator);

    try Handle.refresh(&handle, &old_handle, text, allocator, null);

    try std.testing.expectEqual(@as(usize, 0), handle.file_imports.len);
    try std.testing.expectEqual(@as(usize, 0), handle.cimports.capacity);
}

test "Handle.refresh transfers and switches analysis arena ownership" {
    const allocator = std.testing.allocator;
    const uri = try Uri.parse(allocator, "file:///project/main.zig");
    defer uri.deinit(allocator);

    var handle: Handle = .{
        .uri = uri,
        .tree = undefined,
        .file_imports = &.{},
        .cimports = .empty,
        .lsp_synced = true,
        .impl = .{
            .store = undefined,
            .has_tree_and_source = false,
        },
    };
    defer handle.deinit(allocator);

    const first_text = try allocator.dupeSentinel(u8, "const first = 1;", 0);
    var first_old_handle: Handle = .dead;
    defer first_old_handle.deinit(allocator);
    try Handle.refresh(&handle, &first_old_handle, first_text, allocator, allocator);
    const first_arena = handle.impl.analysis_arena;
    try std.testing.expect(!first_old_handle.impl.analysis_arena.isActive());

    const second_text = try allocator.dupeSentinel(u8, "const second = 2;", 0);
    var second_old_handle: Handle = .dead;
    defer second_old_handle.deinit(allocator);
    try Handle.refresh(&handle, &second_old_handle, second_text, allocator, null);

    try std.testing.expect(!handle.impl.analysis_arena.isActive());
    try std.testing.expect(second_old_handle.impl.analysis_arena.sameStorage(first_arena));
    try std.testing.expectEqualStrings("const first = 1;", second_old_handle.tree.source);
    try std.testing.expectEqualStrings("const second = 2;", handle.tree.source);

    const third_text = try allocator.dupeSentinel(u8, "const third = 3;", 0);
    var third_old_handle: Handle = .dead;
    defer third_old_handle.deinit(allocator);
    try Handle.refresh(&handle, &third_old_handle, third_text, allocator, allocator);

    try std.testing.expect(handle.impl.analysis_arena.isActive());
    try std.testing.expect(!third_old_handle.impl.analysis_arena.isActive());
    try std.testing.expectEqualStrings("const second = 2;", third_old_handle.tree.source);
    try std.testing.expectEqualStrings("const third = 3;", handle.tree.source);

    var store: DocumentStore = undefined;
    store.io = std.testing.io;
    store.allocator = allocator;
    handle.impl.store = &store;
    _ = try handle.getDocumentScope();
    _ = try handle.trigram_store.get(&handle);
}

/// returns `true` if all include paths could be collected
/// may return `false` because include paths from a build.zig may not have been resolved already
/// **Thread safe** takes a shared lock
pub fn collectIncludeDirs(
    store: *DocumentStore,
    allocator: std.mem.Allocator,
    handle: *Handle,
    include_dirs: *std.ArrayList([]const u8),
) error{ Canceled, OutOfMemory }!bool {
    comptime std.debug.assert(supports_build_system);

    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
    defer arena_allocator.deinit();

    const target_info: std.Target = .{
        .cpu = .{
            .arch = builtin.cpu.arch,
            .model = undefined,
            .features = undefined,
        },
        .os = builtin.target.os,
        .abi = .none,
        .ofmt = comptime std.Target.ObjectFormat.default(builtin.os.tag, builtin.cpu.arch),
        .dynamic_linker = std.Target.DynamicLinker.none,
    };
    const arena_allocator_allocator = arena_allocator.allocator();
    const native_paths: std.zig.system.NativePaths = try .detect(arena_allocator_allocator, store.io, &target_info, store.config.environ_map);

    try include_dirs.ensureUnusedCapacity(allocator, native_paths.include_dirs.items.len);
    for (native_paths.include_dirs.items) |native_include_dir| {
        include_dirs.appendAssumeCapacity(try allocator.dupe(u8, native_include_dir));
    }

    const collected_all = switch (try handle.getAssociatedBuildFile(store)) {
        .none => true,
        .unresolved => false,
        .resolved => |resolved| collected_all: {
            const build_config = resolved.build_file.tryLockConfig(store.io) orelse break :collected_all false;
            defer resolved.build_file.unlockConfig(store.io);

            const module = build_config.modules.map.get(resolved.root_source_file) orelse break :collected_all true;

            try include_dirs.ensureUnusedCapacity(allocator, module.include_dirs.len);
            for (module.include_dirs) |include_path| {
                const absolute_path = if (std.Io.Dir.path.isAbsolute(include_path))
                    try allocator.dupe(u8, include_path)
                else blk: {
                    const build_file_path = resolved.build_file.uri.toFsPath(allocator) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.UnsupportedScheme => continue,
                    };
                    const build_file_dirname = std.Io.Dir.path.dirname(build_file_path) orelse continue;
                    break :blk try std.Io.Dir.path.join(allocator, &.{ build_file_dirname, include_path });
                };

                include_dirs.appendAssumeCapacity(absolute_path);
            }
            break :collected_all true;
        },
    };

    return collected_all;
}

/// returns `true` if all c macro definitions could be collected
/// may return `false` because macros from a build.zig may not have been resolved already
/// **Thread safe** takes a shared lock
pub fn collectCMacros(
    store: *DocumentStore,
    allocator: std.mem.Allocator,
    handle: *Handle,
    c_macros: *std.ArrayList([]const u8),
) error{ Canceled, OutOfMemory }!bool {
    comptime std.debug.assert(supports_build_system);

    const collected_all = switch (try handle.getAssociatedBuildFile(store)) {
        .none => true,
        .unresolved => false,
        .resolved => |resolved| collected_all: {
            const build_config = resolved.build_file.tryLockConfig(store.io) orelse break :collected_all false;
            defer resolved.build_file.unlockConfig(store.io);

            const module = build_config.modules.map.get(resolved.root_source_file) orelse break :collected_all true;

            try c_macros.ensureUnusedCapacity(allocator, module.c_macros.len);
            for (module.c_macros) |c_macro| {
                c_macros.appendAssumeCapacity(try allocator.dupe(u8, c_macro));
            }
            break :collected_all true;
        },
    };

    return collected_all;
}

/// returns the document behind `@cImport()` where `node` is the `cImport` node
/// if a cImport can't be translated e.g. requires computing a
/// comptime value `resolveCImport` will return null
/// returned memory is owned by DocumentStore
/// **Thread safe** takes an exclusive lock
pub fn resolveCImport(self: *DocumentStore, handle: *Handle, node: Ast.Node.Index) error{ Canceled, OutOfMemory }!?Uri {
    comptime std.debug.assert(supports_build_system);

    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (self.config.zig_exe_path == null) return null;
    if (self.config.zig_lib_dir == null) return null;
    if (self.config.global_cache_dir == null) return null;

    const index = std.mem.findScalar(Ast.Node.Index, handle.cimports.items(.node), node) orelse return null;
    const hash: CImportHash = handle.cimports.items(.hash)[index];
    const source = handle.cimports.items(.source)[index];

    {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (self.cimports.get(hash)) |result| {
            switch (result) {
                .success => |uri| return uri,
                .failure => return null,
            }
        }
    }

    var include_dirs: std.ArrayList([]const u8) = .empty;
    defer {
        for (include_dirs.items) |path| {
            self.allocator.free(path);
        }
        include_dirs.deinit(self.allocator);
    }

    const collected_all_include_dirs = self.collectIncludeDirs(self.allocator, handle, &include_dirs) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {
            log.err("failed to resolve include paths: {}", .{err});
            return null;
        },
    };

    var c_macros: std.ArrayList([]const u8) = .empty;
    defer {
        for (c_macros.items) |c_macro| {
            self.allocator.free(c_macro);
        }
        c_macros.deinit(self.allocator);
    }

    const collected_all_c_macros = self.collectCMacros(self.allocator, handle, &c_macros) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {
            log.err("failed to resolve include paths: {}", .{err});
            return null;
        },
    };

    const maybe_result = translate_c.translate(
        self.io,
        self.allocator,
        self.config,
        include_dirs.items,
        c_macros.items,
        source,
    ) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        else => |e| {
            log.err("failed to translate cimport: {}", .{e});
            return null;
        },
    };
    var result = maybe_result orelse return null;

    if (result == .failure and (!collected_all_include_dirs or !collected_all_c_macros)) {
        result.deinit(self.allocator);
        return null;
    }

    {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const gop = self.cimports.getOrPutValue(self.allocator, hash, result) catch |err| {
            result.deinit(self.allocator);
            return err;
        };
        if (gop.found_existing) {
            result.deinit(self.allocator);
            result = gop.value_ptr.*;
        }
    }

    self.publishCimportDiagnostics(handle) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {
            log.err("failed to publish cImport diagnostics: {}", .{err});
        },
    };

    switch (result) {
        .success => |uri| {
            log.debug("Translated cImport into {s}", .{uri.raw});
            return uri;
        },
        .failure => return null,
    }
}

fn publishCimportDiagnostics(self: *DocumentStore, handle: *Handle) (std.mem.Allocator.Error || std.Io.File.Writer.Error)!void {
    var wip: std.zig.ErrorBundle.Wip = undefined;
    try wip.init(self.allocator);
    defer wip.deinit();

    const src_path = try wip.addString("");

    for (handle.cimports.items(.hash), handle.cimports.items(.node)) |hash, node| {
        const result = blk: {
            try self.mutex.lock(self.io);
            defer self.mutex.unlock(self.io);
            break :blk self.cimports.get(hash) orelse continue;
        };
        const error_bundle: std.zig.ErrorBundle = switch (result) {
            .success => continue,
            .failure => |bundle| bundle,
        };

        if (error_bundle.errorMessageCount() == 0) continue;

        const loc = offsets.nodeToLoc(&handle.tree, node);
        const source_loc = std.zig.findLineColumn(handle.tree.source, loc.start);

        // assert that the `@intCast` below is safe
        comptime std.debug.assert(std.zig.max_src_size <= std.math.maxInt(u32));

        const src_loc = try wip.addSourceLocation(.{
            .src_path = src_path,
            .line = @intCast(source_loc.line),
            .column = @intCast(source_loc.column),
            .span_start = @intCast(loc.start),
            .span_main = @intCast(loc.start),
            .span_end = @intCast(loc.end),
            .source_line = try wip.addString(source_loc.source_line),
        });

        for (error_bundle.getMessages()) |err_msg_index| {
            const err_msg = error_bundle.getErrorMessage(err_msg_index);
            const msg = error_bundle.nullTerminatedString(err_msg.msg);

            try wip.addRootErrorMessage(.{
                .msg = try wip.addString(msg),
                .src_loc = src_loc,
            });
        }
    }

    {
        var error_bundle = try wip.toOwnedBundle("");
        errdefer error_bundle.deinit(self.allocator);

        try self.diagnostics_collection.pushSingleDocumentDiagnostics(
            .cimport,
            handle.uri,
            .{ .error_bundle = error_bundle },
        );
    }
    try self.diagnostics_collection.publishDiagnostics();
}

pub const UriFromImportStringResult = union(enum) {
    none,
    one: Uri,
    many: []const Uri,

    pub fn deinit(result: *UriFromImportStringResult, allocator: std.mem.Allocator) void {
        switch (result.*) {
            .none => {},
            .one => |uri| uri.deinit(allocator),
            .many => |uris| {
                for (uris) |uri| uri.deinit(allocator);
                allocator.free(uris);
            },
        }
    }
};

/// takes the string inside a @import() node (without the quotation marks)
/// and returns it's uri
/// caller owns the returned memory
/// **Thread safe** takes a shared lock
pub fn uriFromImportStr(
    self: *DocumentStore,
    allocator: std.mem.Allocator,
    handle: *Handle,
    import_str: []const u8,
) error{ Canceled, OutOfMemory }!UriFromImportStringResult {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (std.mem.endsWith(u8, import_str, ".zig") or std.mem.endsWith(u8, import_str, ".zon")) {
        const parsed_uri = handle.uri.toStdUri();
        return .{ .one = try Uri.resolveImport(allocator, handle.uri, parsed_uri, import_str) };
    }

    if (std.mem.eql(u8, import_str, "std")) {
        const zig_lib_dir = self.config.zig_lib_dir orelse return .none;

        const std_path = try zig_lib_dir.join(allocator, &.{ "std", "std.zig" });
        defer allocator.free(std_path);

        return .{ .one = try .fromPath(allocator, std_path) };
    }

    if (std.mem.eql(u8, import_str, "builtin")) {
        if (supports_build_system) {
            switch (try handle.getAssociatedBuildFile(self)) {
                .none, .unresolved => {},
                .resolved => |resolved| {
                    if (resolved.build_file.builtin_uri) |builtin_uri| {
                        return .{ .one = try builtin_uri.dupe(allocator) };
                    }
                },
            }
        }
        if (self.config.builtin_path) |builtin_path| {
            return .{ .one = try .fromPath(allocator, builtin_path) };
        }
        return .none;
    }

    if (!supports_build_system) return .none;

    if (std.mem.eql(u8, import_str, "root")) {
        const root_source_files = switch (try handle.getAssociatedCompilationUnits(self)) {
            .none, .unresolved => return .none,
            .resolved => |root_source_files| root_source_files,
        };
        var uris: std.ArrayList(Uri) = try .initCapacity(allocator, root_source_files.len);
        defer {
            for (uris.items) |uri| uri.deinit(allocator);
            uris.deinit(allocator);
        }
        for (root_source_files) |root_source_file| {
            uris.appendAssumeCapacity(try .fromPath(allocator, root_source_file));
        }
        return .{ .many = try uris.toOwnedSlice(allocator) };
    }

    if (isBuildFile(handle.uri)) blk: {
        const build_file = self.getBuildFile(handle.uri) orelse break :blk;
        const build_config = build_file.tryLockConfig(self.io) orelse break :blk;
        defer build_file.unlockConfig(self.io);

        if (build_config.dependencies.map.get(import_str)) |path| {
            return .{ .one = try .fromPath(allocator, path) };
        }
        return .none;
    }

    switch (try handle.getAssociatedBuildFile(self)) {
        .none, .unresolved => return .none,
        .resolved => |resolved| {
            const build_config = resolved.build_file.tryLockConfig(self.io) orelse return .none;
            defer resolved.build_file.unlockConfig(self.io);

            const module = build_config.modules.map.get(resolved.root_source_file) orelse return .none;
            const imported_root_source_file = module.import_table.map.get(import_str) orelse return .none;
            return .{ .one = try .fromPath(allocator, imported_root_source_file) };
        },
    }
}
