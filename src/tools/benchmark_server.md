# In-process server benchmark

`benchmark_server.zig` drives the LSP server directly through
`sendRequestSync`, so measurements exclude JSON-RPC transport and client
decoding. It opens the given source under an `untitled:///` URI and repeats a
completion request at a fixed position.

```sh
zig build bench-server -Doptimize=ReleaseSafe -- source.zig line character rounds [method] [fresh]
```

`line` and `character` are zero-based. The tool performs five warmups, then
reports min, median, and p90 in microseconds for the measured requests.
`method` defaults to `completion`. A trailing `fresh` argument sends a
whole-document `didChange` before every measured request (alternating a
trailing comment), so result caches miss and the measurement covers the
post-edit path that clients hit after every keystroke.

A trailing `cputime` argument switches the timer from wall clock to this
thread's CPU time (`clock_gettime(THREAD_CPUTIME_ID)`), which removes
scheduler-delay noise on a busy host. It can be combined with `fresh` and
`didChange`, e.g. `... completion fresh cputime`. Under a load average above
20 the wall-clock median varied 17.6% between runs while the CPU-time median
varied 5.2%; the CPU-time minimum also ran ~4% below the wall-clock minimum
because descheduling inflates every wall-clock sample.

## Initial measurements

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe.

| Workload | In-process | Python LSP client |
| --- | ---: | ---: |
| Typed comptime field condition | 13.0 us | ~130 us |
| 2048-field generated `@Struct` | 8998 us | ~10000 us |

The typed condition shows that JSON-RPC transport dominates small requests.
The 2048-field constructor case is server-bound.

Sampling the 2048-field run places most server CPU in `memset`. A first
attempt that cached the zeroed `alignments`, `defaults`, and
`comptime_fields` arrays for all-empty attributes did not move the case
(9179 us versus 8998 us). The call graph attributes the remaining `memset`
to `Value.create` and intern-pool/string-pool setup, so the next step is to
measure those callers separately before changing the constructor path.
Initializing `Value` fields in place instead of a whole-struct assignment
also stayed within noise (8857 us versus 8998 us), so the remaining cost is
spread across type resolution and intern-pool setup rather than one copy.
Caching empty aggregate values for repeated attribute literals regressed
(10242 us versus 8998 us); the cache hash cost exceeds the saved
allocations.

## Constructor argument fast paths

Sampling the same workload with symbols showed two constructor argument
costs rather than generic `memset`:

- `resolveStructFieldAttributes` first evaluated the whole attributes array
  through the comptime value path. For an anonymous sequence of empty struct
  literals this walks every element through full node resolution even though
  the result is three zero-initialized arrays. Resolving that shape from the
  AST instead removed the dominant cost.
- `@Struct` and `@Union` resolved the names expression twice: once through
  `resolveStringListLiteral` and again for the `name_values` used by field
  source metadata. `resolveStringListLiteral` now returns the evaluated
  sequence value so the constructors reuse it.

A second profile showed the names array still costing about a tenth of the
request. `resolveStringListLiteral` now recognizes a sequence of plain string
tokens and resolves the tokens directly instead of first building a comptime
aggregate value. Literals containing escapes keep the decoder path. The same
shape then resolves each name from its token slice; `resolveStringLiteral`
only remains for aliases and escaped literals.

The field type array had the same aggregate-first cost. A literal sequence of
type expressions now resolves each element directly and builds the tuple
type, falling back to the comptime value path when an element is not a type.

A third profile showed scalar integer coercions dominating the literal
initialization: every field coerces the same comptime integer to the same
field type. The analyser now memoizes the int-to-int branch of
`coerceComptimeIPValue` by destination type and source pool index. Narrow
integer binary operations get the same treatment: wide generated code
applies the same update to every field, so the arithmetic result is shared.

The field loop of a wide struct literal also repeated name hashing for the
duplicate check, field type, and comptime default. Generated containers now
look the field position up once and track initialized positions in a bitset.

| 2048-field generated `@Struct` | Median |
| --- | ---: |
| Before | 8623 us |
| Empty attribute fast path | 6435 us |
| Plain string token fast path | 5926 us |
| Token slicing and syntactic field types | 5019 us |
| Scalar integer coercion cache | 4479 us |
| Integer binary result cache | 4058 us |
| Generated field position bitset | 3696 us |
| Literal number evaluation | 3510 us |
| Indexed write type/default lookup and same-type coercion | 3333 us |
| Literal compound-assignment operands | 2936 us |
| Literal-only struct initializers | 2460 us |
| Number literal value cache | 2271 us |
| Direct tuple element resolution | 2202 us |
| Known-type compound-assignment writes | 2075 us |
| Tuple identifier resolution cache | 1976 us |
| Direct local field references | 1931 us |
| Compact generated field records | 1774 us |
| Lazy struct field defaults | 1680 us |
| Interned integer binary fast path | 1642 us |
| Single-pass plain name lists | 1588 us |
| Reused local field values | 1481 us |
| Shared tuple element type pointers | 1401 us |
| Known field positions for writes | 1378 us |
| Shared aggregate field index | 1297 us |
| Literal value type cache | 1192 us |
| Early integer binary cache check | 1137 us |
| Scoped identifier declaration cache | 1129 us |
| Shared-index field metadata lookup | 1119 us |

Literal operands now resolve their number token directly from the
interpreter instead of going through generic binding lookup. Result-location
writes also look up a generated field's type and comptime default in one
indexed query, and skip the coercion walk when a known value already has the
destination type. Compound assignments evaluate a literal right operand
directly in the operand type and write the binary result without re-coercing
it. A struct initializer whose fields are all literal initializers cannot
observe earlier field stores, so it builds the aggregate directly and writes
the result location once. Evaluated number literals are memoized by token
text, `@Struct`/`@Union` resolve tuple element types directly instead of
interning and unpacking an intermediate tuple, and repeated identifier texts
inside one tuple literal share their resolved type.

The last comparisons ran while unrelated builds were using the host, so
they used three alternating pairs of forty-round runs. For the tuple
identifier cache the previous build's run medians were 2050 us, 2034 us, and
2047 us; the cached build's were 1973 us, 1965 us, and 1989 us. For direct
local field references the previous build measured 1977 us, 1977 us, and
1975 us; the current build measured 1925 us, 1935 us, and 1933 us.

`GeneratedField` was 360 bytes, so a 2048-field container wrote about 737 KiB
of field records. The field type and default value now point into the
container's existing arena arrays, shrinking the record to 64 bytes and the
array to about 128 KiB. The previous build measured 1952 us, 1944 us, and
1955 us; the compact build measured 1783 us, 1769 us, and 1770 us.

Struct field attributes also allocated and zeroed a 2048-element `?Type`
default array, about 327 KiB, even when no field had a default. The default
array is now null unless a default is actually declared. The previous build
measured 1765 us, 1768 us, and 1775 us; the current build measured 1672 us,
1685 us, and 1683 us.

Binary operations on two interned integers now check their cached result
before the pointer and vector checks. The previous build measured 1685 us,
1679 us, and 1681 us; the current build measured 1639 us, 1643 us, and 1642
us.

Plain string name lists previously scanned every token three times: once to
detect escapes, once to slice names, and once more inside the syntactic
resolver. A single pass now checks and slices together. Under host load the
forty-round minima were 1644 us, 1631 us, and 1653 us before, and 1584 us,
1591 us, and 1590 us after. Repeated tuple identifier runs also compare
against the previous name before consulting the resolution map; three
hundred-round alternating pairs measured about one percent lower medians.

Field references on local variables already resolve the field value while
validating the access. Compound assignments now reuse that value instead of
walking the reference path a second time, while still freezing the snapshot
path. The previous build measured 1584 us, 1579 us, and 1589 us; the current
build measured 1481 us, 1482 us, and 1479 us.

The tuple element type array also stored a full 152-byte `Type` per field,
about 311 KiB for 2048 fields. It now stores `*const Type` pointers and
shares one value per distinct identifier, shrinking the array to about
16 KiB. The previous build measured 1481 us, 1477 us, and 1496 us; the
current build measured 1393 us, 1408 us, and 1403 us.

Compound assignments previously hashed the field name again when freezing
the snapshot path and when writing through the cell. The local field
reference now carries the materialized field position, used for freezing and
for the in-place write; the generated field metadata is still looked up by
name because a literal's field order can differ from the declaration order.
The previous build measured 1453 us, 1430 us, and 1426 us; the current build
measured 1370 us, 1370 us, and 1393 us.

A struct literal whose fields appear in declaration order produces an
aggregate whose field order matches the generated container. It now shares
the container's name-to-position index instead of building a second
2048-entry index. The previous build measured 1356 us, 1346 us, and 1355 us;
the current build measured 1293 us, 1301 us, and 1296 us.

Literal operands with a known destination type previously walked the type
tag check, the literal value cache, and the coercion cache on every use. A
combined (destination type, literal text) cache now returns the coerced
value directly. The previous build measured 1313 us, 1312 us, and 1302 us;
the current build measured 1190 us, 1189 us, and 1196 us.

Integer binary operations also consulted their result cache only after the
absorbing, remainder, and shift special cases. A cached entry only exists
for operands those cases did not resolve, so the cache is now checked first
when both operand indexes are known. The previous build measured 1183 us,
1185 us, and 1187 us; the current build measured 1137 us, 1134 us, and
1142 us.

Plain name lists now intern their names while resolving tokens and detect
duplicates by interned index. `@Struct`, `@Union`, and `@Enum` reuse those
interned names, and the struct constructor derives field type indexes
directly instead of materializing a separate index array. Three
hundred-round alternating pairs measured about half a percent lower minima,
within host noise.

Local identifier cells also repeated the scope walk and declaration lookup
for every use. The interpreter now caches the declaration by handle,
enclosing scope, and name; the scope key keeps shadowing correct. The
previous build measured 1148 us, 1148 us, and 1133 us; the current build
measured 1129 us, 1132 us, and 1125 us.

When an aggregate shares the generated container's field index, its field
order matches the declaration order, so a write can take the field metadata
directly from the position instead of hashing the name again. The previous
build measured 1137 us, 1137 us, and 1149 us; the current build measured
1128 us, 1114 us, and 1115 us. Together the 8623 us baseline is about 7.7x
faster.

A single-field reference and its path are now allocated together instead of
in two arena allocations. Three hundred-round alternating pairs measured
about one percent lower minima under host load.

Adopting the aggregate value in place on its first write was attempted to
avoid the one-time field array copy. The storage snapshot tests caught a
missed escape path and the change was reverted, so copy-on-write stays. The
remaining profile is spread across the aggregate field array copy, the
constructor arguments, and intern-pool setup.

Identifier names previously went through `Ast.tokenSlice`, which re-runs the
tokenizer for identifiers and builtins because their length is not implied by
the tag. `identifierTokenName` now scans the symbol characters directly for
plain names and `@name` builtins and keeps the decoding path only for escaped
`@"..."` identifiers. The 512-field source-struct workload measured 867.1 us
and 865.8 us before and 834.8 us and 849.9 us after; the 2048-field generated
`@Struct` workload measured 1143.1 us and 1150.4 us before and 1124.0 us and
1125.6 us after.

Wide generated bodies apply the same integer update to every field, so the
binary operation repeats with identical interned operands in a row. The
analyser now keeps the last integer binary result next to the existing result
map and answers consecutive repeats with three index comparisons instead of a
hash lookup. The 512-field workload measured 749.9 us and 747.0 us before and
725.7 us and 713.8 us after; the 2048-field generated `@Struct` workload
measured 1082.3 us and 1097.5 us before and 1064.1 us and 1076.4 us after.

In safe modes `Allocator.alloc` poisons every allocation with `undefined`, so
a wide array costs a full buffer write before its first store. The tuple
shape of an anonymous struct is now validated before its element array is
allocated, and the struct-literal field array and tuple element array are
allocated without the poison because a following loop fills them completely.
Source struct literals also reserve the duplicate-name map up front instead of
growing it field by field. The 512-field workload measured 629.5 us and
629.7 us before and 607.9 us and 608.2 us after; the 2048-field generated
`@Struct` workload measured 1037.0 us and 1043.0 us before and 970.6 us and
964.2 us after.

Asking a value for its type went through `fromIP`, whose release-safe
validation reads the intern pool under its lock. Field writes ask for the same
scalar type in a row, so the analyser now remembers the last interned value
type and answers repeats without touching the pool. The 512-field workload
measured 658.9 us and 662.7 us before and 629.4 us and 632.3 us after; the
2048-field generated `@Struct` workload measured 1036.6 us and 1039.8 us
before and 1002.9 us and 1054.8 us after.

Copy-on-write cell clones used `Allocator.dupe`, which poisons the new array
before the copy overwrites it. The clone now allocates without the poison pass
and copies directly. The 512-field workload measured 599.5 us and 587.3 us
before and 577.3 us and 567.1 us after; the 2048-field generated `@Struct`
workload measured 952.6 us and 954.7 us before and 897.9 us and 862.4 us
after.

Evaluated expression results embedded an optional capture target, whose
pointee snapshot is about 680 bytes. Every `statement` call returned that
structure by value, so each statement moved about 856 bytes. The capture
target is now stored in the arena and the result holds a pointer, shrinking
the value to about 176 bytes. The 512-field workload measured 580.9 us and
583.9 us before and 562.0 us and 565.5 us after; the 2048-field generated
`@Struct` workload measured 866.4 us and 902.6 us before and 843.5 us and
862.9 us after.

Compound assignments also asked the intern pool for the operand type and
whether each operand is a vector on every write, although consecutive writes
share the same destination type. Both answers are now remembered for the last
destination and value type. The 512-field workload measured 583.6 us and
588.8 us before and 571.3 us and 578.0 us after; the 2048-field generated
`@Struct` workload measured 922.4 us and 876.4 us before and 876.3 us and
874.3 us after.

Statement execution asked `blockStatements` and `fullVarDecl` about every
statement before switching on the node tag, so each statement parsed its tag
three times. The tag is now read once and block statements and variable
declarations dispatch from it directly. The 512-field workload measured
536.9 us and 539.0 us before and 522.3 us and 524.4 us after; the 2048-field
generated `@Struct` workload measured 835.8 us and 835.1 us before and
821.3 us and 821.6 us after.

`tokenToLoc` also re-ran the tokenizer for number literals, which every
literal operand lookup and completion path pays for. Number literals now
reuse the tokenizer's `int`/`float` scanning rules directly, with an
equivalence test covering integers, hex, binary, octal, floats, exponents,
and range-operator boundaries. The 512-field workload measured 529.6 us and
526.6 us before and 526.7 us and 525.3 us after; the 2048-field generated
`@Struct` workload measured 822.8 us and 823.0 us before and 809.7 us and
817.5 us after.

Local variable lookups resolved the innermost scope for every identifier by
walking the scope tree, which also passed the document scope by value at each
level. The interpreter now remembers the resolved scope together with the
source range where it remains innermost: the range ends at the next child
scope, and the document scope pointer is reused. The 512-field workload
measured 521.0 us and 523.2 us before and 495.3 us and 493.3 us after; the
2048-field generated `@Struct` workload measured 827.8 us and 816.2 us before
and 803.6 us and 804.2 us after.

Source struct literals resolved every field type by name through the document
scope, even when the literal listed the fields in declaration order. When the
literal matches the container's field members positionally, the type now comes
from the member declaration node directly, with the primitive fast path
applying as before; reordered or partial literals keep the name lookup. The
duplicate-name map is also arena-allocated now, avoiding its deinit pass. The
512-field workload measured 502.8 us and 497.3 us before and 448.9 us and
444.2 us after; the init-only variant measured 132.2 us and 132.0 us before
and 79.3 us and 79.0 us after (1.67x). These runs overlapped unrelated host
load, so the absolute numbers are higher than earlier records; the
alternating pairs remain consistent.

The remaining duplicate-name map hashed every literal field name. For a
positional literal the names are unique exactly when the container declares
them once, so the map is skipped and the field index built for the resulting
value reports duplicates instead; a duplicate result falls back to the
destination type exactly like the map did. Member type expressions are also
collected once instead of re-reading each member declaration. The 512-field
workload measured 453.2 us and 446.2 us before and 431.6 us and 432.3 us
after; the init-only variant measured 79.3 us and 79.8 us before and 64.7 us
and 65.5 us after (1.22x).

Literal operands still hashed their text for the destination-type cache on
every use, although wide bodies repeat the same literal in a row. The analyser
now remembers the last (destination, text) answer and compares the text
directly. The 512-field workload measured 428.5 us and 425.3 us before and
411.3 us and 409.9 us after; the 2048-field generated `@Struct` workload
measured 810.1 us and 807.1 us before and 793.8 us and 802.2 us after.

Field writes asked for generated field metadata by position, and when the
destination had no generated metadata the name lookup repeated the same miss.
Source structs hit that path on every write, so the fallback now only runs
when metadata exists but the position check failed. The 512-field workload
measured 409.3 us and 405.0 us before and 389.4 us and 388.0 us after; the
2048-field generated `@Struct` workload measured 760.6 us and 764.4 us before
and 755.8 us and 753.6 us after.

Write helpers also took the destination type by value, copying about 150
bytes per call. The destination now stays a pointer, and tuple field accesses
test the stored value's type in place. The 512-field workload measured 378.7
us and 379.1 us before and 366.5 us and 366.9 us after; the 2048-field
generated `@Struct` workload measured 746.9 us and 749.7 us before and 735.3
us and 740.0 us after.

Compound assignments passed both operands through `internVectorOperand` and
the general binary resolver on every write, copying the operand types each
time, although consecutive statements repeat the same interned operands. The
interpreter now remembers the last (operation, left, right) result before any
operand copy. The 512-field workload measured 368.0 us and 367.3 us before and
330.1 us and 330.0 us after; the 2048-field generated `@Struct` workload
measured 751.0 us and 746.3 us before and 713.0 us and 710.6 us after.

Local variable lookups resolved the declaration's name token on every use.
The declaration cache now stores that token with the declaration, so the cell
lookup only hashes the name. The 512-field workload measured 334.0 us and
331.5 us before and 321.4 us and 325.9 us after; the 2048-field generated
`@Struct` workload measured 774.9 us and 709.2 us before and 705.6 us and
711.7 us after. Passing the destination type by pointer through the compound
operand helpers was also tried; it measured about 4% slower and was reverted.

Identifier names also went through a location helper that repeated the
delimiter checks and the token tag assertion. The plain-name and `@name`
scans are now inline, with escaped identifiers keeping the decoding path. The
512-field workload measured 317.8 us and 319.0 us before and 307.8 us and
310.5 us after; the 2048-field generated `@Struct` workload measured 696.1 us
and 706.3 us before and 682.7 us and 690.7 us after.

The per-write comptime-field answer check now inlines: the cached-answer
comparison stays small and the container scan moved to a cold helper. The
literal destination tag query also moved behind the literal memo, whose
entries are only stored after validation. The 512-field workload measured
306.0 us and 306.5 us before and 292.7 us and 293.3 us after; the 2048-field
generated `@Struct` workload measured 678.4 us and 676.1 us before and 660.3
us and 655.5 us after.

Literal operands also paid the resolver call on every use even when the memo
answered them. The interpreter wrapper now answers the repeated (destination,
text) case itself and only calls the resolver on a miss. The 512-field
workload measured 290.7 us and 290.0 us before and 281.5 us and 284.0 us
after; the 2048-field generated `@Struct` workload measured 638.0 us and
651.1 us before and 641.5 us and 634.5 us after.

Blocks without `defer` or `errdefer` still scanned every executed statement a
second time to look for deferred expressions. The block loop now records
whether any defer exists and skips that unwind scan entirely. The 512-field
workload measured 282.3 us and 281.1 us before and 279.1 us and 278.8 us
after (800-round alternating pairs under high host load).

Generated struct and union constructors also allocated their `GeneratedField`
records with the allocator's poison pass, even though a following loop writes
every record. Those arrays, plus the anonymous-literal type and default
arrays, are now allocated without the poison. The 2048-field generated
`@Struct` workload measured 652.6 us and 637.0 us before and 622.5 us and
606.9 us after; the 2048-field constructor workload measured 1763.5 us and
1750.6 us before and 1702.0 us and 1701.3 us after.

Constructor name lists and syntactic type lists still sliced every element
through `Ast.tokenSlice`, which re-runs the tokenizer for string and
identifier tokens. Plain string literals are now scanned between their quotes
(escapes keep the general path), and tuple identifier elements reuse the
direct name scan. The 2048-field generated `@Struct` workload measured 617.5
us and 618.7 us before and 591.6 us and 592.1 us after; the 2048-field
constructor workload measured 1768.1 us and 1696.7 us before and 1582.8 us
and 1608.7 us after.

`sourceIndexToTokenIndex` narrowed a window of tokens and then re-tokenized
up to 64 of them to find the one containing the index. That window regularly
reached far past the index, so every completion paid for the source tail: a
512-field source with 160 KiB of trailing comments cost 404.5 us per request
instead of 285.0 us. The function now finds the first token starting at or
after the index with one binary search and slices at most two tokens with
`tokenToLoc`. On the unmodified 512-field source (cursor at end of file) the
alternating pairs measured 283.0 us and 283.1 us before and 290.9 us and
291.5 us after, a code-layout side effect; the isolated call dropped from
2648 ns to 111 ns in a debug-build comparison, and the generated and
constructor workloads measured within one percent of the previous build.

Constructor name and type lists also allocated their output arrays with the
allocator's poison pass before filling every element. Those arrays, the
interned-name array, and the generated field-source array now skip the poison.
The 2048-field constructor field completion measured 1069.5 us and 1072.5 us
before and 1035.9 us and 1038.2 us after; the global completion over the same
source measured 1593.8 us and 1580.4 us before and 1525.7 us and 1530.4 us
after. The 2048-field generated `@Struct` workload measured 590.8 us and
584.8 us before and 575.7 us and 574.3 us after.

The widest remaining safe-build cost in field completions is the completion
item buffer itself: `Completions.ensureUnusedCapacity` reserves one entry per
field and `Allocator.alloc` poisons the whole buffer, which is about 500 KiB
for 2048 items and a third of that request. An allocator wrapper cannot skip
it because the poison happens in `Allocator.alloc` after the vtable call, and
storing items behind pointers would force a copy when the response is
assembled. Removing it needs a custom item container or a build that does not
poison undefined memory.

The completion item buffer is now grown without the allocator's poison pass:
`Completions` keeps items in insertion order and maps labels to their index,
so the response still sees one contiguous slice while the large buffer is
never zeroed. The 2048-field constructor field completion measured 1051.3 us
and 1050.4 us before and 692.5 us and 693.8 us after; the global completion
over the same source measured 1590.2 us and 1542.0 us before and 1546.8 us
and 1530.1 us after. The 512-field source-struct workload measured 295.6 us
and 293.9 us before and 292.7 us and 290.8 us after.

Field and completion name indexes now use a shared open-addressing map that
grows its entry array with `rawAlloc`, so building a wide index no longer
zeroes every slot first. The map keeps a one-byte control array and stops
lookups at the first empty slot; entries are never removed. The 512-field
workload measured 291.1 us and 291.1 us before and 288.9 us and 287.8 us
after; the 2048-field constructor field completion measured 689.0 us and
686.9 us before and 639.9 us and 642.2 us after; the global completion over
the same source measured 1477.7 us and 1484.5 us before and 1438.0 us and
1435.6 us after. The 2048-field generated `@Struct` workload measured 575.5
us and 585.5 us before and 562.7 us and 563.8 us after.

Field writes also queried the generated-field and generated-index maps on
every store. A one-entry memo now answers repeats, validated against both map
sizes so a constructor running mid-evaluation invalidates it. The 2048-field
generated `@Struct` workload measured 571.7 us and 560.4 us before and 562.5
us and 558.5 us after; the 512-field workload and the constructor field
completion stayed within run-to-run variation.

Completion details for container-typed declarations printed every field, so a
2048-field type produced a detail string of tens of kilobytes twice per global
completion. Declarations whose type is a container with more than 16 fields
now use the truncated declaration form in the detail, matching the form
already used elsewhere; smaller containers keep the full text. The 2048-field
constructor global completion measured 1525.4 us and 1542.4 us before and
1346.0 us and 1314.3 us after. The field completion over the same source and
the 512-field workload stayed within run-to-run variation.

Deciding whether a type function needs the comptime interpreter walked every
node of its body, including the thousands of string and type literals in wide
constructor arguments. Array and struct literals whose elements are plain
literal leaves now answer "no evaluation needed" without visiting those nodes.
The 2048-field constructor field completion measured 650.2 us and 643.6 us
before and 608.1 us and 599.0 us after; the global completion over the same
source measured 1275.5 us and 1289.3 us before and 1170.4 us and 1184.1 us
after. The generated `@Struct` and 512-field workloads stayed within
run-to-run variation.

Wide struct and union completions also formatted each field's type for the
item detail, even when thousands of fields share one type. Each run of equal
types is now formatted once and reused. The 2048-field constructor field
completion measured 604.3 us and 605.8 us before and 589.2 us and 591.9 us
after; the generated `@Struct` and global completion workloads stayed within
run-to-run variation.

Generated struct completions also overwrote each field detail by formatting
the field type again, once per field. Equal interned types now share one
formatted string. The 2048-field constructor field completion measured 591.0
us and 599.3 us before and 546.8 us and 563.2 us after. The generated
`@Struct` workload stayed within run-to-run variation.

Local variable lookups hashed the declaration key (handle, enclosing scope,
name) for every identifier use. A one-entry memo now compares those fields
directly, which consecutive statements in a loop body usually match. The
512-field workload measured 289.6 us and 289.1 us before and 272.4 us and
272.9 us after; the 2048-field generated `@Struct` workload measured 554.6 us
and 556.8 us before and 543.6 us and 541.0 us after.

Even when the declaration memo above hit, every use still hashed the
declaration's (handle, token) to find its value cell. The memo now carries the
resolved cell as well, so a hit returns it directly; declaring a `var` clears
the memo because a loop body gives the variable a fresh cell each iteration.
The 512-field workload measured 274.4 us and 276.3 us before and 237.0 us and
237.3 us after; the 2048-field generated `@Struct` workload measured 551.4 us
and 545.3 us before and 522.8 us and 507.3 us after. The constructor field
completion and the global completion over the same source stayed within
run-to-run variation.

Probing the shared name map compared keys through the out-of-line
`mem.eql`, whose call overhead dominated for short field names. The map now
compares keys up to 16 bytes inline with the same word comparison the
standard library uses. The 512-field workload measured 239.8 us and 236.8 us
before and 235.4 us and 233.0 us after; the 2048-field generated `@Struct`
workload measured 524.0 us before and 498.7 us after. The 2048-field
constructor field completion stayed within run-to-run variation.

Loop bodies resolved every field token from scratch on each iteration: the
identifier text was scanned again and its name hashed into the aggregate's
field index. A direct-mapped table now remembers the name range and field
position per token while evaluation is inside a loop; the table is sized from
the aggregate width and skips straight-line bodies entirely. The 512-field
workload measured 232.6 us and 233.1 us before and 224.6 us and 224.0 us
after. The 2048-field generated `@Struct` workload has no loop, so its tokens
are visited once; it measured 496.5 us and 495.1 us before and 505.1 us and
503.6 us after, the cost of the extra branch on a single pass.

Completion in an incomplete expression rebuilt a recovery source and parsed
the whole file on every request, which was about forty percent of the global
completion cost. The server now keeps the last recovery parse for each
snapshot kind and reuses it while the document bytes and cursor index match.
The 2048-field constructor global completion measured 1181.3 us and 1174.4 us
before and 699.0 us and 690.3 us after. The field completion over the same
source and the 512-field workload stayed within run-to-run variation.

Every request created a fresh analyser, so a wide `@Struct` construct was
re-interned on each completion request: the identity hash ran twice, a
2048-field map was built, and a new struct was appended to the pool that was
never freed. The pool now remembers generated structs by constructor identity
hash and the per-request map reserves its slot with a precomputed hash, so a
repeated analysis reuses the interned struct and skips the field map. The
2048-field constructor field completion measured 533.4 us before and 495.2 us
after; the global completion over the same source measured 701.2 us before and
619.1 us after; the generated `@Struct` workload measured 501.9 us before and
469.8 us after. Process peak resident memory for 3000 constructor field
completion requests dropped from about 270 MiB to about 31 MiB.

Editing text above a wide constructor shifts its token indices, so the
identity hash changes and the previous request's interned struct would not be
found. Generated structs are now also indexed by field content, and a reuse
only considers structs interned before the current analysis started, so
distinct constructs in one request stay separate. The 2048-field constructor
field completion stayed within run-to-run variation of the identity cache
result, and its peak resident memory remains about 31 MiB instead of growing
with every edited request.

Generated unions and enums were re-interned per request in the same way as
structs, so a wide `@Union` grew the pool on every completion request. Both
now use the identity-keyed reuse and a precomputed identity hash, with the
duplicate-value validation still running on first creation. The 2048-field
generated union completion measured 530.9 us and 540.8 us before and 515.0 us
and 505.3 us after, and its peak resident memory for 2000 requests dropped
from about 144 MiB to about 31 MiB. The struct and field workloads stayed
within run-to-run variation.

The generated-container identity hash rehashed every field name string on
each analysis, even though the field map needs interned names anyway. The
identity now carries the interned names (interning them up front when a
caller did not provide them) and hashes the indices instead of the text. The
2048-field constructor field completion measured 605.4 us and 608.0 us before
and 591.6 us and 589.4 us after; the global completion over the same source
measured 741.0 us and 729.0 us before and 719.1 us and 695.5 us after; the
generated `@Struct` workload measured 497.5 us before and 468.4 us after. The
source-struct workloads stayed within run-to-run variation.

Completion items formatted their sort text through `allocPrint` and joined
each field name with its type through a format string. Wide completions now
format the score number on the stack and copy the label and detail parts
directly. The 2048-field constructor field completion measured 487.4 us and
486.0 us before and 467.3 us and 466.0 us after; the generated `@Struct`
workload measured 486.0 us before and 468.4 us after. The global completion
and source-struct workloads stayed within run-to-run variation.

Generated field completions overwrote each item detail with another format
string, so a wide container formatted 2048 details twice. The overwrite now
joins the name and type text directly, sharing the helper used by the
analyser's field completions. The 2048-field constructor field completion
measured 457.2 us, 458.3 us, and 459.2 us before and 431.7 us, 436.0 us, and
432.1 us after. The union and global completions improved by a similar amount
and the source-struct workloads stayed within run-to-run variation.

Wide `@Struct` and `@Union` name lists were scanned and interned on every
analysis, even though the document bytes were unchanged. The document store
now caches resolved lists of 64 or more names, keyed by the literal node and
the document source allocation, length, and hash; the cache keeps at most 16
lists and drops them wholesale. The 2048-field constructor field completion
measured 445.7 us and 442.7 us before and 346.4 us and 345.6 us after; the
global completion measured 734.8 us and 734.0 us before and 480.6 us and
484.0 us after; the generated union completion measured 577.4 us before and
446.3 us after; the generated `@Struct` workload measured 605.6 us before and
532.5 us after. Peak resident memory stayed about 31 MiB, and a new test
covers that edited documents resolve the new names.

Generated field completions looked up every field's completion item by name
after `dotCompletions` had just appended them in the same order. When the
appended item count matches the generated field count, the details are now
applied by position (with a label check per item) instead of hashing each
name into the completion label index. The 2048-field constructor field
completion minima measured 337.0 us, 330.8 us, and 336.6 us before and
324.7 us, 323.4 us, and 321.8 us after; the union completion improved by a
similar amount and the other workloads stayed within run-to-run variation.

Wide all-empty field-attribute lists were re-scanned syntactically on every
analysis to produce zeroed alignment and comptime arrays. The document store
now caches those arrays for lists of 64 or more attributes under the same
document-bytes key as the name lists, and the source hash is computed once per
analysis instead of once per cached list. The 2048-field constructor field
completion minima measured 320.5 us and 319.1 us before and 316.1 us and
318.0 us after; the global completion measured 465.9 us and 464.7 us before
and 447.9 us and 451.9 us after. The union and source-struct workloads stayed
within run-to-run variation.

The generated-container identity hash updated the hasher once per interned
name, alignment, comptime flag, and enum value. Those arrays are tightly
packed, so they are now hashed in one pass each. The 2048-field constructor
field completion minima measured 324.8 us and 318.5 us before and 298.4 us and
300.5 us after; the global completion minima measured 370.8 us and 379.8 us
before and 334.6 us and 342.0 us after. The union and generated `@Struct`
workloads improved by a similar amount and the source-struct workload stayed
within run-to-run variation.

Field dot completions still joined each field name and formatted type with
`allocPrint`. The struct and union arms now use the same direct join as the
other completion paths. The 2048-field constructor field completion minima
measured 297.3 us, 294.4 us, and 293.7 us before and 278.7 us, 280.1 us, and
279.2 us after; the union completion improved by about three percent and the
global and source-struct workloads stayed within run-to-run variation.

The wide field-attribute cache was consulted after the syntactic all-empty
scan, so cached lists still visited every attribute literal. The lookup now
runs first. The 2048-field constructor field completion minima measured
282.1 us, 282.5 us, and 281.7 us before and 266.1 us, 265.9 us, and 267.2 us
after; the global completion measured 401.3 us and 405.8 us before and
357.9 us and 357.3 us after. The union and source-struct workloads stayed
within run-to-run variation.

The generated-container identity equality compared every field name string.
Since equal names intern to equal indices in one pool, the check now compares
the interned index arrays when both sides have them. The union completion
minima measured 294.0 us before and 287.4 us after and the generated
`@Struct` workload minima measured 382.8 us before and 370.2 us after; the
constructor, global, and source-struct workloads stayed within run-to-run
variation.

Generated struct and union completions formatted every field detail in
`dotCompletions` and then overwrote it with the generated field's own detail.
The caller now tells `dotCompletions` to skip field details when generated
fields will be applied afterwards. The 2048-field constructor field completion
minima measured 259.5 us, 258.4 us, and 259.4 us before and 240.5 us, 240.7 us,
and 241.1 us after; the union completion measured 300.3 us before and 277.0 us
after. The global and source-struct workloads stayed within run-to-run
variation.

Wide field-type tuples (`&.{ usize, ... }`) were resolved element by element
on every analysis. Lists of 64 or more elements are now cached on the
document store when there are no generic bindings and no enclosing container,
with the resolved interned types stored persistently. The 2048-field
constructor field completion minima measured 237.5 us, 238.9 us, and 239.8 us
before and 215.8 us, 208.6 us, and 216.0 us after; the global completion
measured 302.0 us and 306.1 us before and 261.1 us and 263.8 us after; the
union completion measured 278.1 us before and 258.7 us after. The
source-struct workload stayed within run-to-run variation.

The generated-container identity hash ran every field type through the
generic `Type` hasher and rehashed each field source's URI. Interned type
values now hash only their index and field sources only their token (the
source URI is already hashed at the top). The 2048-field constructor field
completion minima measured 221.3 us and 221.9 us before and 188.0 us and
188.4 us after; the global completion minima measured 252.3 us and 249.9 us
before and 186.0 us and 189.3 us after; the union completion minima measured
251.8 us before and 219.4 us after; the generated `@Struct` workload minima
measured 379.2 us before and 360.9 us after.

Wide dot completions inserted every field into the completion label index
even though the index was only queried when the caller needed to overwrite
or merge items. When the completion list is empty and the labels are unique,
items are now appended without indexing; the index is rebuilt on demand and
deduplicates in place with the same merge rules. The 2048-field constructor
field completion minima measured 187.8 us, 187.5 us, and 187.4 us before and
168.5 us, 168.1 us, and 168.1 us after; the union completion minima measured
219.1 us before and 195.5 us after. The global, generated `@Struct`, and
source-struct workloads stayed within run-to-run variation.

Generated-container identity equality ran every field type through
`Type.eql` and compared each field source's URI string. Interned type payloads
are now compared inline and field sources that share a handle skip the URI
comparison (the same handle always has the same URI). The 2048-field
constructor field completion minima measured 168.7 us, 168.3 us, and 167.4 us
before and 156.3 us, 155.6 us, and 155.6 us after; the global completion
minima measured 187.1 us before and 158.8 us after; the union completion
minima measured 196.5 us before and 185.2 us after.

The comptime interpreter's needs-evaluation scan visited every empty `.{ }`
attribute literal in wide constructor calls, building a full struct-init view
per element. Empty struct-init nodes are now recognized directly as literal
leaves, so the whole attribute list is skipped. The 2048-field constructor
field completion minima measured 156.8 us, 158.2 us, and 157.8 us before and
148.2 us, 148.8 us, and 147.1 us after; the global completion minima measured
159.3 us before and 145.2 us after; the union completion minima measured
185.8 us before and 174.8 us after. The generated `@Struct` and
source-struct workloads stayed within run-to-run variation.

The comptime needs-evaluation scan ran on every request for each type
function body even though it only inspects syntax. Verdicts are now cached on
the document store, keyed by URI, body node, and source bytes. The 2048-field
constructor field completion minima measured 150.9 us and 153.3 us before and
140.5 us and 140.2 us after; the global completion minima measured 148.1 us
and 145.9 us before and 128.9 us and 125.4 us after; the union completion
minima measured 181.8 us and 180.7 us before and 168.0 us and 170.3 us after.
The 512-field workload stayed within run-to-run variation.

Field-name completion copied every generated field name out of the string
pool and rebuilt the field-name index for each request. Generated containers
now keep a stable, contiguous name block with precomputed labels, and the
document store's field index is built once from that block and reused. The
2048-field constructor field completion minima measured 137.6 us and 140.2 us
before and 112.2 us and 113.8 us after; the global completion minima measured
124.5 us and 126.3 us before and 104.9 us and 105.5 us after; the union
completion minima measured 166.0 us and 165.3 us before and 146.4 us and
148.9 us after. The 512-field source-struct workload stayed within run-to-run
variation.

Generated-container identity hashing fed every field type through the generic
`autoHash` helper, and identity equality compared each interned type
element-by-element even when both sides reused the same persistent type
array. Interned type indexes are now packed into a stack buffer and hashed in
blocks (the byte stream is unchanged), and equal type-array pointers short
circuit equality. The 2048-field constructor field completion minima measured
108.2 us and 113.0 us before and 102.5 us and 103.8 us after; the global
completion minima measured 104.2 us and 102.8 us before and 93.6 us and
89.9 us after; the union completion minima measured 142.0 us and 147.9 us
before and 134.9 us and 136.8 us after. The 512-field source-struct workload
stayed within run-to-run variation.

Completion sort text formatting routed every kind rank through the generic
decimal formatter even though ranks are single digits. Scores below ten are
now encoded with one byte addition. The 2048-field constructor field
completion minima measured 106.7 us and 107.6 us before and 100.0 us and
99.0 us after; the union completion minima measured 143.0 us and 141.9 us
before and 135.5 us and 133.0 us after. The global and 512-field workloads
stayed within run-to-run variation.

The generated-field completion loop confirmed each item by comparing its
label against the field name, even when `dotCompletions` had just appended one
item per field in order. `dotCompletions` now reports that layout, so the
loop indexes the item array directly. The 2048-field constructor field
completion minima measured 97.3 us and 96.9 us before and 93.5 us and 93.2 us
after; the union completion minima measured 131.8 us and 131.7 us before and
126.5 us and 129.0 us after. The global and 512-field workloads stayed within
run-to-run variation.

Wide field completion appended each item by value, copying a full
`completion.Item` out of a temporary for every field. Unique-label field
lists now reserve the array slot and fill it directly. The 2048-field
constructor field completion minima measured 87.8 us and 88.9 us before and
81.2 us and 83.2 us after; the union completion minima measured 129.3 us and
128.7 us before and 112.0 us and 113.3 us after; the generated `@Struct`
workload measured 338.7 us and 355.8 us before and 334.4 us and 336.0 us
after. The global and 512-field workloads stayed within run-to-run variation.

Generated-field details were allocated one string at a time. The completion
loop now sizes a single detail buffer from the run-cached type texts and
fills it in place. The 2048-field constructor field completion minima
measured 86.0 us and 86.3 us before and 81.3 us and 82.1 us after; the union
completion minima measured 114.8 us and 114.3 us before and 110.9 us and
109.5 us after. The global and 512-field workloads stayed within run-to-run
variation.

Completion sort texts were allocated one small string per item. The response
loop now reserves sort texts from 1 KiB chunks, keeping the single-pass
layout. The 2048-field constructor field completion minima measured 81.9 us
and 78.0 us before and 77.9 us and 73.5 us after; the union completion minima
measured 102.9 us and 102.3 us before and 99.1 us and 99.8 us after. The
global and 512-field workloads stayed within run-to-run variation.

The insert and replace ranges of a completion edit share their start, but the
response loop converted that position twice, scanning the document prefix
each time. The start position is now computed once. The global completion
minima measured 95.0 us and 88.5 us before and 90.1 us and 84.8 us after; the
union completion minima measured 99.5 us and 99.3 us before and 97.6 us and
97.9 us after. The 2048-field constructor and 512-field workloads stayed
within run-to-run variation.

Completion snapshots parse a recovery source once per cursor position, but
each request rebuilt the document scope by walking the whole AST. The cached
snapshot now owns a lazily built document scope that snapshot handles share.
The global completion minima measured 89.3 us and 94.6 us before and 63.9 us
and 64.7 us after; the 2048-field constructor, union, and 512-field workloads
stayed within run-to-run variation.

The generated-container identity hash walked every field type on each
request even when the type list came from the persistent wide-list cache.
Cached type lists now store their packed-index hash, and identities hash that
value instead of the array. The 2048-field constructor field completion
minima measured 76.2 us and 76.7 us before and 71.7 us and 71.7 us after; the
global completion minima measured 64.1 us and 64.3 us before and 55.3 us and
54.3 us after; the union completion minima measured 104.8 us and 104.5 us
before and 99.2 us and 99.4 us after. The 512-field workload stayed within
run-to-run variation.

Completion ranges converted byte indexes to line/character positions by
scanning the document prefix for every edit. Cached snapshots now carry a
line-start index, and the range helpers use a binary search plus a short
within-line scan. The global completion minima measured 49.5 us and 49.2 us
before and 45.9 us and 45.9 us after; the 2048-field constructor, union, and
512-field workloads stayed within run-to-run variation.

The wide field completion loops write one detail and one sort text per item;
the small length and write helpers are now inlined. Unique-label field lists
also reserve item slots without allocating label-index capacity they never
query. The 2048-field constructor field completion medians measured 71.5 us
and 72.1 us before and 71.4 us and 70.9 us after; the global completion
minima measured 45.8 us and 45.9 us before and 46.5 us and 48.6 us after.
The union and 512-field workloads stayed within run-to-run variation.

Union field alignment resolution walked every attribute element with
`Ast.fullStructInit` on each request. Wide alignment lists now use the same
source-keyed document cache as the other wide tuples. The union completion
minima measured 98.7 us and 99.4 us before and 81.0 us and 81.0 us after.
The constructor, global, and 512-field workloads stayed within run-to-run
variation.

Generated containers rebuilt their per-field metadata array on every request
even when no field had a source or default, which are the only per-request
parts. Such arrays now use the stable name block and persistent type
pointers, and are built once per container. The 2048-field constructor field
completion minima measured 66.3 us and 66.2 us before and 63.5 us and 63.4 us
after; the global completion minima measured 45.9 us and 45.8 us before and
41.0 us and 40.9 us after; the union completion minima measured 76.3 us and
76.2 us before and 75.0 us and 74.8 us after. The 512-field workload stayed
within run-to-run variation.

Generated field details were rendered and copied on every request even though
the text depends only on the container's interned fields. Detail blocks are
now rendered once into persistent storage and sliced for later requests. The
2048-field constructor field completion minima measured 64.0 us and 67.8 us
before and 49.6 us and 47.1 us after; the union completion minima measured
75.5 us and 75.5 us before and 59.4 us and 59.3 us after. The global and
512-field workloads stayed within run-to-run variation.

Generated field items still received their sort text in the response loop.
The cached presentation block now also stores each field's sort text, so
later requests assign both detail and sort text directly. The 2048-field
constructor field completion minima measured 50.0 us and 50.0 us before and
43.1 us and 43.0 us after; the union completion minima measured 63.3 us and
63.1 us before and 57.0 us and 57.5 us after. The global and 512-field
workloads stayed within run-to-run variation.

Every request converted its LSP position to a byte index by scanning the
document prefix. Document handles now keep a lazily built line index that
refresh moves out with the old tree, so the conversion uses a binary search
plus a within-line scan. The 2048-field constructor field completion minima
measured 43.0 us and 43.1 us before and 40.8 us and 41.0 us after; the global
completion minima measured 43.6 us and 43.6 us before and 41.8 us and 41.8 us
after; the union completion minima measured 57.1 us and 56.3 us before and
55.8 us and 54.6 us after. The 512-field workload stayed within run-to-run
variation.

Wide field lists built every completion item from a literal, writing all
464 bytes of `completion.Item` including the unused optional fields. Reserved
unique-label slots are now zeroed in one memset and field items write only
label, kind, and detail; a completion-suite test pins the zeroed bytes to the
item defaults. The 2048-field constructor field completion minima measured
41.1 us and 40.9 us before and 35.1 us and 33.9 us after; the union
completion minima measured 54.9 us and 54.6 us before and 50.5 us and 51.3 us
after. The global and 512-field workloads stayed within run-to-run variation.
The completion suite is now at 727 pass / 2 known failures (729 total).

Pre-filling `textEdit`, `filterText`, and detail truncation during the
generated-field assignment pass, so the response loop could skip them, did
not help: the 2048-field constructor minimum moved from 32.0 us to 38.0 us
and the union minimum from 47.0 us to 52.7 us. The response loop still
iterates the full item array, so moving work into the earlier pass added
cache traffic without removing the later sweep. The change was reverted.

The regular (non-recovery) completion path still converted edit positions by
scanning the document prefix, because only recovery snapshots carried a line
index. All completion range helpers now use `Handle.getLineStarts`, which
reuses a snapshot's index or builds the document's own index once per
version. The 2048-field constructor field completion minima measured 33.4 us
and 31.8 us before and 29.8 us and 30.1 us after; the global completion
minima measured 39.2 us and 39.5 us before and 34.0 us and 34.2 us after; the
union completion minima measured 47.2 us and 47.2 us before and 45.3 us and
45.4 us after. The 512-field workload stayed within run-to-run variation.

Creating an untagged generated union resolved `builtin.mode` through the
comptime interpreter on every request to decide the default runtime safety.
The verdict depends only on the declaration context and the builtin module's
bytes, so it is now cached with both in the key (parameterless contexts
only). The union completion minima measured 48.6 us and 47.7 us before and
37.8 us and 37.0 us after. The constructor, global, and 512-field workloads
stayed within run-to-run variation.

The comptime interpreter re-sliced the same variable token whenever a loop
body resolved a cell. Identifier names are now cached by node, so repeated
iterations skip the token-to-name conversion. The 512-field source-struct
workload minima measured 218.5 us and 222.2 us before and 214.3 us and
214.5 us after. The constructor and union workloads stayed within run-to-run
variation.

The loop field-token cache was sized from the aggregate width, but a field
statement spans several tokens, so distinct field tokens kept evicting each
other in the direct-mapped table. The table is now scaled for the token span
(still capped), so later loop iterations hit. The 512-field source-struct
workload minima measured 215.3 us and 211.3 us before and 209.2 us and
210.8 us after.

Compound assignments to a local aggregate field built a heap reference
bundle for every statement, even though a known field position writes
directly through the cell. The fast path now uses the cell and position and
only builds a reference for the name-based fallback. The 512-field
source-struct workload minima measured 215.4 us and 212.4 us before and
202.3 us and 200.8 us after. The constructor, global, and union workloads
stayed within run-to-run variation.

Caching the cell an identifier node resolves to (invalidated by `var`
declarations) did not move the 512-field workload: medians stayed at about
200 us with and without it, so the memo was reverted.

Wide-list caches and the completion snapshot cache hashed the full document
source on every request to build their keys. Document handles now keep the
source hash lazily and drop it when `refresh` replaces the tree, so later
requests reuse it. The global completion minima measured 36.7 us and 36.8 us
before and 34.0 us and 34.0 us after; the 2048-field constructor field
completion minima measured 32.4 us and 32.0 us before and 31.0 us and 31.0 us
after. The union and 512-field workloads stayed within run-to-run variation.

Resolving the return type of a parameterless type function re-ran its body
on every request. Interned results are now cached by function node, source
bytes, and an analysis generation that any document, build-config, or server
config change bumps. The 2048-field constructor field completion minima
measured 31.0 us and 30.8 us before and 29.5 us and 30.3 us after; the global
completion minima measured 34.0 us and 33.9 us before and 30.7 us and
30.8 us after; the union completion minima measured 36.6 us and 36.7 us
before and 32.7 us and 33.2 us after. The 512-field workload returns a
source container type, which is not interned, so it stayed unchanged.

Extending the type-function result cache to calls with an empty (but
non-null) generic binding map broke comptime result-location and storage
tests: that path can execute the interpreter, whose result depends on caller
context such as runtime-safety state. The extension was reverted; only the
parameterless static path is cached.

A narrower retry cached only the non-interpreter call path (empty bindings,
`comptimeInterpreterNeeded` false). It passed both suites but slowed the
constructor and union workloads by about 50%: the hit skipped
`createComptimeStructType`, so the request-local generated-field maps stayed
empty and completions fell back to the generic struct path. The global
workload improved by about 35% because it only needs declaration types. The
extension was reverted; populating those maps from the persistent metadata
would be a prerequisite.

Generated field items received their cached detail and sort text in a second
pass over the item array. `dotCompletions` now takes the cached presentation
block and writes both while filling each item's slot, so the follow-up pass
is skipped when the block is valid. The union completion minima measured
31.8 us and 33.0 us before and 29.5 us and 29.3 us after; the constructor,
global, and 512-field workloads stayed within run-to-run variation (an
earlier non-inlined variant regressed the constructor by about 7%).

The non-interpreter call path of a type function still rebuilt its generated
struct on every request. Its interned result is now cached too, and a cache
hit rebuilds the request-local generated-field maps from the persistent
metadata, so completions keep taking the generated-field path. Only struct
results with persistent metadata are stored; unions keep creating so runtime
safety stays correct. The 2048-field constructor field completion minima
measured 29.8 us and 30.0 us before and 25.0 us and 24.8 us after; the global
completion minima measured 30.6 us and 31.0 us before and 19.9 us and
20.0 us after. The union and 512-field workloads stayed within run-to-run
variation.

Generated unions skipped the static call cache because their runtime-safety
verdict is request-local. The cache entry now records that verdict (and only
stores unions without a source tag), and a hit rebuilds the union field maps
and safety state exactly like a fresh creation. The union completion minima
measured 29.6 us and 29.5 us before and 23.8 us and 24.4 us after. The
constructor, global, and 512-field workloads stayed within run-to-run
variation.

Global completions append the snippet, keyword, and primitive lists on every
request, indexing each label. The three lists are now merged and deduped at
comptime, and short existing lists filter them with a linear label scan
instead of hash inserts. The global completion minima measured 20.2 us and
20.2 us before and 19.3 us and 19.0 us after. The constructor, union, and
512-field workloads stayed within run-to-run variation.

For error-containing sources `completionAtIndex` computed the position
context again after the regular completion, which had already computed it
for the same tree and cursor. The context is now computed once and passed
into the internal completion. The 2048-field constructor minima measured
24.7 us and 24.6 us before and 24.5 us and 24.5 us after; the global, union,
and 512-field workloads stayed within run-to-run variation.

The analysis-generation bump added earlier lived in `Handle.refresh`, which
unit tests call with a hand-built handle whose store pointer is undefined;
three `DocumentStore` tests segfaulted in the full suite. The bump now runs
at the store-backed refresh call site, and a full `zig build test` passes
with only the three known failures (1359/1362).

The interpreter's literal fast path (a stack check for repeated number
literals) is now inlined into the compound assignment statement. The
512-field source-struct minima measured 196.9 us and 198.3 us before and
195.8 us and 195.5 us after (medians 201.3/200.9 us to 198.5/197.6 us). The
constructor, global, and union workloads stayed within run-to-run variation.

Every completion item built its text edit through a helper that re-checked
the shared insert/replace ranges and the client capability branch. The
ranges are now validated once per response and items construct the union
inline. The 2048-field constructor field completion minima measured 24.3 us
and 24.1 us before and 24.2 us and 23.8 us after (medians 25.5 us to
25.0 us); the union completion minima measured 24.0 us and 23.5 us before
and 24.1 us and 23.1 us after. The global and 512-field workloads stayed
within run-to-run variation.

Generated field items used to be filled by the response loop after the dot
completion pass: every item got its edit, filter text, detail truncation, and
sort text there. The dot pass now writes the cached detail and sort text plus
the shared edit directly into reserved item slots, so the response loop skips
those items when they cover the whole list. The 2048-field constructor field
completion minima measured 24.0 us and 24.4 us before and 20.5 us and 20.4 us
after (medians 25.0/25.2 us to 20.8/20.9 us); the union completion minima
measured 23.5 us and 23.3 us before and 20.0 us and 20.0 us after. The global
and 512-field workloads stayed within run-to-run variation.

Writing whole prepared items into uninitialized slots (skipping the zeroing
memset) regressed the 2048-field constructor minima from 20.8 us and 20.8 us
to 21.3 us and 22.3 us; the union minima moved from 20.0 us and 20.1 us to
21.0 us and 21.4 us. The vectorized clear is cheaper than the extra scalar
stores, so the reserved slots stay zeroed and prepared items keep writing
only the fields they use.

Field access completions resolved the receiver type from scratch on every
request because each request starts with an empty analyser binding cache. The
resolved type is now cached in the document store, keyed by the cursor, the
edit location, the source allocation and hash, and the analysis generation.
Only interned results are stored, and a hit rebuilds the generated-container
field maps before completions run. The 2048-field constructor minima measured
20.2 us and 21.4 us before and 18.3 us and 18.9 us after (medians 21.0/21.8
us to 18.6/22.2 us under load); the union minima measured 19.6 us and 21.4 us
before and 18.0 us and 18.5 us after. The global and 512-field workloads
stayed within run-to-run variation.

Disabling bounds checks in the prepared field loops (the cached start arrays
were validated against the field count) stayed within run-to-run variation:
the constructor minima moved from 18.0 us and 18.1 us to 18.3 us and 18.4 us,
while the union minima moved from 17.6 us and 17.7 us to 17.5 us and 17.6 us.
The checks are predictable and free, so the loops keep them.

Type functions that need the comptime interpreter were excluded from the
type-function result cache, so every request re-ran bodies such as
`@Struct`-based field tables. Interpreted results that are source containers
are now cached too: the container's scope and its captured comptime bindings
are stored by token, and a hit rebuilds the type with a request-local binding
map. Only bindings interned in the pool and keyed in the function's own file
are stored. The 512-field interpreted minima measured 197.5 us and 199.0 us
before and 5.3 us and 5.3 us after; the 2048-field interpreted minima measured
322.9 us and 322.7 us before and 13.6 us and 13.5 us after. The constructor,
union, and global workloads stayed within run-to-run variation. The end-to-end
LSP benchmark (1024 fields, asserted `items: [2]u8` on every request) measured
34.3 us minimum and 43.2 us median, down from the previous 190.3 us minimum.

The static type-function fallback (no generic bindings) rescanned the body
for a return statement on every request because source-container results
were not cacheable. Container results with no captured display state are now
stored like interpreted results and rebuilt from the declaration scope. The
2048-field interpreted minima measured 13.5 us and 13.7 us before and 5.1 us
and 5.2 us after; the 512-field interpreted minima moved from 5.3 us to
5.1/5.2 us. The constructor, union, and global workloads stayed within
run-to-run variation.

## Other request families

The harness accepts an optional method argument (`hover`, `definition`,
`documentSymbol`, `semanticTokens`, `references`) so the same in-process
measurement covers more than completions.

On a generated 966-line file with 360 top-level declarations (120 structs,
120 functions, 120 constants), `ReleaseSafe`, 100 rounds:

| Request | Position | Median |
| --- | --- | ---: |
| `textDocument/completion` (global) | inside a function body | 803.7 us |
| `textDocument/semanticTokens/full` | - | 1277.3 us |
| `textDocument/documentSymbol` | - | 227.1 us |
| `textDocument/hover` | local usage | 15.6 us |
| `textDocument/definition` | local usage | 1.6 us |
| `textDocument/references` | function name | 1.3 us |

Phase timers on a smaller 40-declaration file showed semantic tokens spending
about 415 us of 450 us in the AST walk and 55 us in analyser teardown;
disabling declaration type resolution inside the walk removed 154 us.
Document symbols spent all 249 us in the symbol build. Both profiles place
roughly 40-50% of the time in `memset` with inlined callers, so the next step
is attributing those calls before changing the builders.

Document symbols converted their output through an `ArrayList` that poisoned
the whole buffer on allocation and again for every child slice. The converter
now reserves the exact `[]DocumentSymbol` with an uninitialized allocation and
fills it through a cursor. The 966-line/360-declaration file measured
225.3 us and 224.5 us minimum before and 207.5 us and 207.3 us after
(medians 228.4/226.7 us to 211.7/215.2 us); a 3002-line file with about 4000
symbols measured 1546.1 us, 1582.5 us, and 1585.7 us before and 1452.2 us,
1455.7 us, and 1450.7 us after. The full suite stays at 1366/1369 with the
three known failures.

The document symbol walk also grew an `ArrayList` stack one entry per open
node. The stack now uses an uninitialized slice sized to the AST node count,
which is the maximum possible depth. The 3002-line/4000-symbol file measured
1390.0 us, 1400.4 us, and 1414.0 us minimum before and 1376.4 us, 1378.1 us,
and 1376.9 us after; the 966-line file moved from 204.6/206.5/203.9 us to
202.0/202.0/204.0 us. Peak resident memory changed by 16 KiB (30,932,992 to
30,949,376 bytes). Writing list slots by hand instead of `append` to skip the
allocator's uninitialized fill stayed within run-to-run variation and was
reverted.

## Memset attribution attempts

`sample` attributes 40-60% of the semantic token, document symbol, and global
completion profiles to `memset`, but the callers are hidden by inlining. A
link-time `memset` interceptor was attempted to count calls and sizes; the
byte-loop implementation was rewritten by the compiler into a `memset` call,
so the instrumented binary stalled and the approach was abandoned. A counting
allocator showed global completion making only 22 allocations per request but
about 1 MiB in total, so the profile is not small-allocation fill overhead.
Routing the analyser's request-scoped maps through the request arena (to
avoid malloc/free churn) measured within run-to-run variation and was
reverted. The next attribution attempt needs a profiler with inline stacks
(for example a symbolized Tracy capture) rather than `sample`.

The position mapping array (four entries per symbol) was also filled with the
allocator's uninitialized pattern before every entry was written. It now uses
an uninitialized allocation. The 966-line file measured 201.8/201.7/203.8 us
minimum before and 195.6/195.8/196.1 us after (medians 203.1/203.2/205.7 us
to 197.1/197.4/197.5 us); the 3002-line/4000-symbol file measured
1377.3/1401.0/1379.7 us before and 1336.4/1352.9/1364.8 us after.

## Analyser lookup caches in the request arena

The analyser's request-scoped lookup caches (bindings, callsites, literal
values, enum literals, comptime coercions, and type-function dependencies)
were freed one map at a time on every request. In safe builds `Allocator.free`
fills the whole allocation before releasing it, so tearing the caches down
cost about 8% of a semantic-token request. The caches now allocate from the
request arena and `Analyser.deinit` skips their frees; the arena reset
reclaims them. Store-owned cache blocks (generated field details, generated
fields, string lists, tuple types, struct attributes, union alignments) now
explicitly allocate from `store.allocator` instead of relying on
`analyser.gpa` being the same allocator.

The 966-line/360-declaration file measured: semantic tokens 1243.1/1244.6/
1248.4 us minimum before and 1131.0/1117.8/1121.5 us after (medians
1265.7/1270.1/1257.8 us to 1148.8/1144.7/1128.1 us); global completion
802.0/801.2/801.3 us before and 680.6/680.4/689.7 us after (medians
812.4/805.5/806.3 us to 687.8/687.7/717.8 us); the 512-field interpreted
workload 5.21/5.25/5.17 us before and 4.63/4.63/4.67 us after. Document
symbols and the 2048-field constructor stayed within run-to-run variation.
The full suite passes 1366/1369 with the three known failures and no leaks.

The harness also accepts `inlayHint` (the requested line is used as the range
end, so the whole file is covered) and `signatureHelp`. On the same 966-line
file, a full-file inlay hint request measured 564.2 us minimum and 583.4 us
median, and signature help inside a call argument measured 19.0 us. Sampling
the inlay hint request places about half of its time in the same binding and
type resolution path as semantic tokens, so no separate optimization was
attempted; clients normally request only the visible range.

Global completion grew the item list and its label index once per
declaration. `completeGlobal` now reserves both for the collected symbol
count before the loop. The 966-line/360-declaration file measured
690.8/690.2/690.1 us minimum before and 680.7/683.8/681.0 us after (medians
704.2/693.6/693.7 us to 683.3/686.8/684.5 us). The three-declaration global
workload and semantic tokens stayed within run-to-run variation.

Two follow-up ideas on the same workload did not pay off. Pre-reserving the
collected declaration list in `collectAllSymbolsAtSourceIndex` regressed
global completion from about 681 us to 702-704 us minimum, both when the
capacity was derived from the enclosing scopes and from the root declaration
count, so the growth path stays. Skipping the response loop entirely (which
would leave items without edits) only removed about 2-8 us of the roughly
680 us request, so fusing item preparation into the append path is not worth
the added complexity.

## Semantic token result cache

`textDocument/semanticTokens/full` recomputed the whole document on every
request. The encoded token payload is now cached in the document store,
keyed by the document source allocation and hash, the analysis generation,
the offset encoding, and the partial/overlapping flags; any document edit
bumps the analysis generation, so entries cannot go stale. The store owns a
copy of the payload and keeps at most four document versions.

On the 966-line/360-declaration file a repeated request measured
1127.8/1121.8 us minimum before and 0.08 us after (the cache-hit path only
hashes the key), with identical payloads. The semantic token feature tests
pass and the full suite stays at 1367/1369 with the two known failures and
no leaks.

## Document symbol result cache

Document symbols recomputed the whole tree on every request. The handler now
caches the tree in the document store, keyed by the source allocation and
hash, the analysis generation, and the offset encoding. The store keeps a
deep copy: children arrays are cloned into store memory while names and
details are source slices valid for the same generation. At most four
document versions are retained. On the 966-line/360-declaration file a
repeated request measured 197.8/199.7 us minimum before and 0.08 us after,
with identical trees. A new test requests document symbols twice and compares
the trees element by element; the full suite stays at 1368/1370 with the two
known failures and no leaks.

## Folding range result cache

`textDocument/foldingRange` is a whole-document request whose payload is a
flat array of scalar structs. The handler now caches it in the document store
with the same key shape as the semantic token and document symbol caches
(source allocation and hash, analysis generation, offset encoding) and keeps
up to sixteen versions. On the 966-line/360-declaration file a repeated
request measured 150.8 us before and 0.08 us after. A new test requests
folding ranges twice and compares the results; the full suite stays at
1369/1371 with the two known failures and no leaks.

The three document-wide caches were also validated over a real stdio session
against a `ReleaseSafe` build: repeated `documentSymbol`, `semanticTokens/full`,
and `foldingRange` requests returned byte-identical payloads, and a
`textDocument/didChange` that renamed a field (`alpha` to `beta`) made the next
requests reflect the edit, confirming the generation keyed invalidation. Two
environment quirks surfaced during the validation and are not caused by these
changes: the server resolves `zig env` through the guarded `zig` wrapper on
this host, which can block while other builds hold the tree guard, and an
`exit` notification with an empty object for `params` hits a parse error that
also reproduces on a pre-cache binary (sending `params: null` exits cleanly).

## Folding range comment scan

Comment folding searched for the line start before every token's trivia
range, rescanning the whole prefix for each of the thousands of tokens in a
file. The line start is now computed only when a `//` comment is actually
found in the trivia. With the result cache disabled for measurement, folding
range generation on the 966-line/360-declaration file measured 150.0/145.4/
149.1 us minimum before and 81.2/82.0/83.5 us after (medians 150.5/151.8/
157.8 us to 84.7/82.7/88.9 us), roughly 45% faster on the path that runs
after every edit. The full suite stays at 1370/1372 with the two known
failures and no leaks.

Adjacent tokens usually leave no trivia between them, but the folding range
builder still called the comment scanner for every token. The scan is now
skipped when the previous token ends exactly at the next token start. With
the result cache disabled for measurement, the 966-line file medians moved
from 83.1/85.7/84.5 us to 81.3/82.0/82.6 us (minima stayed within run-to-run
variation). The full suite stays at 1370/1372 with the two known failures and
no leaks.

Workspace symbols located each declaration's line start by scanning from the
file start to the declaration, once per declaration with a cached line —
quadratic in the number of declarations per file. The handle's line index now
provides the start directly and is built lazily for files that actually
match; the backward scan remains only as a fallback when the cached line is
out of range or starts after the declaration. The workspace symbol tests
pass (7/7) and the full suite stays at 1370/1372 with the two known failures.
The single-file benchmark harness has no workspace trigram store, so this
change is validated structurally rather than with a timing run.

## Shared type formatting buffer

`stringifyTypeOf`, `stringifyTypeVal`, `stringifyFunction`, and
`stringifyParameter` each created a fresh `std.Io.Writer.Allocating` and
returned `toOwnedSlice`, so every completion item paid a growth chain plus an
exact-size reallocation. The analyser now owns one growing buffer: each call
clears it and copies the formatted bytes into the request arena. A flag
routes a re-entrant call (none exist today) to a private buffer.

Global completion on the 966-line/360-declaration file, ABBA interleaved,
21 rounds per run. First series compared the baseline against sharing only
the two type stringifiers (8 runs each): minima 685.9 us before and 680.2 us
after, medians 694.5 us and 689.0 us. A three-way series then compared the
baseline, type-only, and all four stringifiers (6 runs each): minima
681.7/674.8/673.8 us and medians 685.5/678.5/677.8 us, so the function and
parameter stringifiers add little on top of the type path. A follow-up
interleaved run of the final refactored helper measured minima 681.2 us
before and 676.9 us after (medians 688.4 us and 681.6 us). The 2048-field
constructor stayed within noise (18.2-18.6 us minima) and a full-file inlay
hint request stayed at about 150 us. The full suite stays at 1370/1372 with
the two known failures and no leaks.

## Packed node resolution cache keys

`resolveBindingOfNodeInternal` cached bindings in maps keyed by `NodeWithUri`
(a node index plus a full URI). A global completion request performs about
965 cache lookups, and each hashed the node and the URI and compared the URI
string while probing. The analyser now assigns each URI a dense per-request
id and packs it with the node index into a `u64`, so lookups hash and compare
8 bytes; the three resolution maps use `std.AutoHashMapUnmanaged(u64, ?Binding)`.

Global completion on the 966-line/360-declaration file, ABBA interleaved,
21 rounds per run: minima 703.4/709.1/682.3/684.5/683.4/682.0 us before and
596.3/597.2/617.0/598.6/597.7/591.6 us after (averages 690.8 us and 599.7 us,
about 13% faster). A full-file inlay hint request moved from 147.7-148.5 us
to 135.1-135.4 us (about 9%). Hover (16.1-16.5 us), the 2048-field
constructor (18.1-18.4 us), and the document symbol cache-hit path stayed
within noise. The full suite stays at 1370/1372 with the two known failures
and no leaks.

## Paged node binding cache

The resolution caches still paid to grow a hash map from empty on every
request: a global completion inserts 844 entries, and doubling growth
rehashes about 2040 entries in total. Sampling attributed roughly half of
the request to that growth because the request arena keeps every replaced
array. Node indexes are dense, so the three caches are now a paged direct
table: a page table keyed by `(uri id, page index)` holds 512-entry pages
that map a node index to a dense value index, and pages are materialized on
first insert (2 KB each).

Global completion on the 966-line/360-declaration file, three-way ABBA
interleaved (baseline / packed-key hash map / paged table), 21 rounds per
run: minima 684.7/683.6/682.8/684.3/705.6/680.8 us, 597.9/598.1/598.8/
597.7/601.2/597.3 us, and 567.0/566.3/566.5/569.7/567.8/565.8 us (averages
687.0, 598.5, 567.2 us). The paged table is about 17% faster than the
original baseline and 5% faster than the packed-key hash map. A full-file
inlay hint request moved from 135.0-135.3 us to 127.0-127.5 us. Hover
(16.3-16.8 us) and the 2048-field constructor (18.0-18.5 us) stayed within
noise. The full suite stays at 1370/1372 with the two known failures and no
leaks.

## Chunked binding values

The paged binding table still stored its values in a growing array list, and
the request arena keeps every replaced array. Sampling attributed most of
the remaining completion request to that growth: each doubling allocated a
fresh array, touched new pages, and copied every entry. Values now live in
fixed 16-entry chunks that are appended without copying; the page slot still
stores the dense value index. Pages also shrank from 512 to 128 entries so a
small request materializes less memory.

Global completion on the 966-line/360-declaration file, ABBA interleaved,
21-31 rounds per run: minima 559.7-568.3 us before and 328.2-341.8 us after
(averages about 565 us and 332 us), roughly 40% faster and about half of the
original 687 us baseline. A full-file inlay hint request moved from
127.3-131.9 us to 94.4-97.1 us. Hover stayed at 16.75-16.79 us; an
intermediate 32-entry chunk variant regressed it to 17.5 us because the
first chunk allocated 1.5 KB per request, which is why the chunk is smaller.
The 2048-field constructor stayed at 18.2-18.5 us. The full suite stays at
1370/1372 with the two known failures and no leaks.

## Number literal map reserve

After the binding cache changes, sampling placed about a tenth of a global
completion request in `number_literal_values.put`: the string-keyed map
still walked its doubling growth steps on every request. Once the map has
grown to capacity 32 (only document-wide requests get that far), it now
reserves capacity for 128 entries in one step. Small requests never reach
the threshold and pay nothing.

Global completion on the 966-line/360-declaration file, ABBA interleaved,
31 rounds per run: minima 324.5-328.3 us before and 305.4-310.5 us after
(averages about 326.5 us and 308.0 us, about 5.5% faster). Hover
(16.6-17.3 us), a full-file inlay hint request (94.7-95.0 us), and the
2048-field constructor (18.4-19.1 us) stayed within noise. The full suite
stays at 1370/1372 with the two known failures and no leaks.

## Semantic token buffer reservation

The harness now supports the post-edit path described above. A post-edit
`semanticTokens/full` request on the 966-line/360-declaration file spent
about a fifth of its time growing the token buffer: each doubling copied the
previous contents and the request arena keeps every replaced array. The
builder now reserves one entry per source token (five `u32`s) before walking
the tree; exceeding the estimate still falls back to normal growth.

ABBA interleaved, 21 rounds per run: minima 973.0/954.3/948.3/956.1/947.5/
954.6 us before and 848.3/870.9/861.5/871.9/841.5/845.7 us after (averages
955.6 us and 856.6 us, about 10% faster; medians 978.7 us and 881.3 us).
Completion (310-312 us), the cached repeat request (0.08 us), and the
2048-field constructor (18.2-18.5 us) stayed within noise. The full suite
stays at 1371/1372 with the remaining signature-help comptime case.

## Comment scan jumps to special bytes

`handleComments` scanned every byte of the gap between tokens looking for
comment or literal starts. The scan now uses `std.mem.findAny` to jump to
the next backslash, quote, or slash, so ordinary code is skipped by the
vectorized search (the boundary checks are also explicit now). Post-edit
`semanticTokens/full` on the 966-line/360-declaration file, ABBA
interleaved, 21 rounds per run: minima 869.1/832.0/823.6/899.8/897.7/
891.8 us before and 849.5/824.6/827.1/881.3/839.2/827.4 us after
(averages 869.0 us and 841.5 us, about 3% faster; medians 922.6 us and
887.5 us). The full suite stays at 1371/1372 with the remaining
signature-help comptime case.

## Document scope capacity sampling threshold

The document scope pre-sizes its declaration containers from the AST node
count, and only sampled declaration density for trees above 4096 nodes.
Generated sources just below that threshold (the 966-line benchmark file
has 3973 nodes) kept the baseline estimate and grew the lookup map and
declaration list several times. The density sample now starts at 1024
nodes, which estimates 512 declarations instead of 197 for the benchmark
file.

Post-edit `semanticTokens/full`, ABBA interleaved, 21 rounds per run:
minima 832.8/863.3/833.3/856.0/867.7/859.3 us before and
804.1/808.1/808.6/840.9/833.5/838.4 us after (averages 852.1 us and
822.3 us, about 3.5% faster; medians 911.4 us and 868.2 us). Completion
(310-342 us) and post-edit document symbols (about 242 us) stayed within
run-to-run variation. The full suite stays at 1371/1372 with the remaining
signature-help comptime case.

## Scaling audit

A 9,002-line file (1,800 generated declarations, about 9.3x the benchmark
file) was measured with the `fresh` mode to look for superlinear paths.
Warm global completion and post-edit requests scale roughly with input:

| Request | 966 lines | 9,002 lines | Ratio |
| --- | ---: | ---: | ---: |
| Completion (warm) | 330 us | 2,895 us | 8.8x |
| Semantic tokens (post-edit) | 842 us | 9,039 us | 10.7x |
| Inlay hints (post-edit) | 205 us | 1,776 us | 8.7x |
| Document symbols (post-edit) | 228 us | 2,758 us | 12.1x |
| Folding ranges (post-edit) | 84 us | 1,018 us | 12.1x |

Sampling the large-file folding request shows the cost is the two linear
passes over tokens and nodes, not a quadratic scan, and the post-edit loop
is dominated by reparsing (about 0.9 ms per edit on the large file), which
happens in the untimed `didChange` handler. Skipping the doc-comment token
scan when a file has no doc comments was tried and stayed within noise, so
the scan remains.

## Doc comment extraction

Completions collect doc comments for every declaration. The extraction
built a line list and then joined it into a second allocation, and a
function declaration's comments were collected twice: once by the resolved
function type and again by `declToCompletion`. The collector now sizes the
joined text up front and fills it in one allocation, and `declToCompletion`
reuses the doc comments already attached to a resolved function type.

A 2,162-line file whose declarations each carry a 3-line doc comment
measured: minima 839.7/805.3/814.5/817.8/810.8/803.8 us before and
715.6/718.2/719.6/735.3/733.7/726.4 us after (averages 815.3 us and
724.8 us, about 11% faster; medians 822.0 us and 731.4 us). The doc-free
benchmark file stayed within noise (about 306-312 us), and the full suite
stays green (1372/1372 with all analysis and build-runner checks).

## Doc comment collection only for documentation requests

Resolving a function type collected its doc comments eagerly, even though
semantic tokens and document symbols never display them. The analyser now
carries a `collect_doc_comments` flag (default on) that those two handlers
turn off.

Post-edit `semanticTokens/full` on the doc-comment-heavy file, ABBA
interleaved, 21 rounds per run: minima 1984.8/1993.2/2009.2/2002.5/2047.2/
2012.5 us before and 1873.5/1863.7/1858.2/1848.2/1871.0/1904.5 us after
(averages 2008.2 us and 1869.9 us, about 7% faster; medians 2038.1 us and
1954.6 us). Document symbols on the same file stayed within noise (about
515 us), the doc-free benchmark file stayed within noise (about 800 us),
and the full suite stays green.

## Single doc block without a join

Completion joined a declaration's doc blocks into a new string even when
there was only one block, which is the common case. A single block is now
used directly; only multiple blocks allocate a joined string.

The doc-comment-heavy completion workload measured minima
715.5/724.3/740.6/721.5/713.0/736.7 us before and
701.1/709.5/724.6/701.9/709.7/698.1 us after (averages 725.3 us and
707.5 us, about 2.5% faster). The doc-free benchmark file is unaffected
because items without documentation never reach this path.

## Hover skips call specialization at declarations

Hovering a declaration name resolved the declaration's type and then
scanned every node overlapping the cursor to look for an enclosing call to
specialize with. At a declaration there is no enclosing call, so on a
2,022-line file the scan cost about 80 us of a 101 us hover.

Hover now skips that scan when the hovered token is the declaration's own
name token. Big-file hover on a function declaration measured minima
101.5/102.4/101.8/101.8/101.3/100.5 us before and
21.9/21.7/21.9/22.0/22.1/21.6 us after (about 4.6x faster). Hover on a
small file and at call sites is unchanged (about 17 us), and the full
suite stays green.

## Inlay hints specialize calls directly

Inlay hints specialized each call's parameter types by asking the analyser
to find the enclosing call from a source position, which scanned every
node overlapping that position. The hint writer already has the call node,
so it now specializes with the node directly. A 2,402-line file with 800
call sites measured minima 2,433.9/2,437.6/2,446.7/2,523.2/2,450.4/
2,493.3 us before and 183.3/176.8/174.1/174.5/173.2/175.5 us after (about
14x faster). The doc-free benchmark file stayed within noise (about
93 us), and the full suite stays green.

## Lazy function doc comments did not pay off

Making `Type.docComments` extract function documentation on demand instead
of collecting it during type resolution removed the eager work for
requests that never display documentation, but completion then extracted
the same block twice per function (the declaration path and the type
path), which made the doc-comment-heavy completion workload about 17%
slower (715 to 840 us). The per-request `collect_doc_comments` gate and the
completion-side reuse remain the better trade-off; the experiment was
reverted.

## References compare the target name first

The references walk classified every identifier with
`std.zig.isPrimitive` before comparing it to the target symbol name. The
name comparison now runs first, so primitive classification only happens
for the identifiers that actually match. A 9,002-line file measured minima
783.1/769.5/777.4/777.7/780.2/766.0 us before and
750.1/743.8/737.7/750.8/743.9/744.9 us after (averages 775.6 us and
745.2 us, about 4% faster); the 966-line file moved from about 72.5 us to
68.5 us. The full suite stays green.

## Shared generic call types

Resolving `std.AutoHashMapUnmanaged([]const u8, *const Item)` repeated the
full generic substitution for every declaration that instantiated it; a
1,002-line file with 200 identical instantiations spent about 60% of a
global completion request there. `resolveFunctionTypeFromCallPrefix` now
shares the substituted function type between identical instantiations
within a request, keyed by the callee node, its container, the resolved
callable type, and the exact argument bindings.

Global completion on that file, ABBA interleaved, 21 rounds per run:
minima 2888.0/2869.6/2914.8/2923.5/2943.3/2880.8 us before and
2286.9/2329.0/2283.7/2285.1/2275.1/2273.7 us after (averages 2903.3 us and
2288.9 us, about 21% faster). A follow-up attempt to also cache the
type-function re-evaluation regressed by about 2% (the key's binding
digest cost exceeded the saved work), so only the substitution is shared.
The plain benchmark file stayed within noise (about 307 us), and the full
suite is green.

## Generic substitution without bindings

`DeclWithHandle.resolveType` substitutes a member's resolved type with the
container's bound parameters after resolving it. Members of non-generic
containers (including the root containers of imported files) have no bound
parameters, but the substitution still rebuilt the whole type tree and
hashed every nested type into the `visiting` set to detect cycles. The
type function of `std.AutoHashMapUnmanaged` (whose return value is a
generic container) made that no-op walk about 2.4 us per lookup, once per
member access.

`resolveGenericType` now returns the input unchanged when the binding map
is empty, except for value kinds whose `typeOf` round-trip normalizes
their representation (`enum_value`, `string_value`, `type_info_value`,
`comptime_value`, `ip_index`, `either`), which keep the general path.

Global completion on the 200-instantiation file, ABBA interleaved, 21
rounds per run: minima 2301.2/2324.3/2322.8/2336.4/2437.5/2350.8 us
before and 1715.4/1708.5/1684.9/1701.6/1727.8/1754.0 us after (averages
2345.5 us and 1715.4 us, about 27% faster). The plain benchmark file,
hover, references, inlay hints, and fresh-edit semantic tokens stayed
within noise; the doc-comment-heavy completion workload measured about
2% faster (713.2/722.6 us before and 698.3/698.9 us after). The full suite
is green.

## Doc comment slices skip re-tokenization

`collectDocComments` sliced every doc comment line twice, once to size
the joined text and once to copy it. `Ast.tokenSlice` re-runs the
tokenizer for comment tokens because only token starts are stored, so a
three-line comment paid six tokenizer runs. Doc comment tokens end at the
line break, so the text is now sliced directly: a vectorized
`findScalarPos` locates the `\n` and a preceding `\r` is trimmed, which
matches the tokenizer's end position including CRLF sources.

Doc-comment-heavy completion, ABBA interleaved, 21 rounds per run:
minima 712.7/717.8/710.0/718.3 us before and 651.5/658.3/648.8/647.1 us
with the direct slice (averages 714.7 us and 651.4 us, about 9% faster).
Scanning for `\n` only instead of any of `\r\n` moved the same workload to
608.2/605.3/601.8/609.7 us (average 606.2 us, about 15% faster overall).
Plain and 200-instantiation completion, hover, and fresh-edit semantic
tokens stayed within noise, and the full suite is green.

## Comptime arguments reuse the resolved value for string bindings

For every comptime parameter, call specialization checked
`resolveStringLiteral` to bind string arguments. That lookup resolves the
argument's binding with comptime evaluation enabled and then follows
aliases, but the loop had already resolved the same argument into
`argument_value` a few lines earlier. Type arguments such as `[]const u8`
or `*const Item`, which are the common case for comptime parameters, were
resolved twice per parameter.

The string check now reads the bytes from `argument_value` when it is a
string value and only falls back to `resolveStringLiteral` when no value
was found, keeping the alias-aware lookup for unresolved arguments.

Global completion on the 200-instantiation file, ABBA interleaved, 21
rounds per run: minima 1654.0/1711.3/1707.5/1685.5 us before and
1555.4/1570.3/1566.5/1554.9 us after (averages 1689.6 us and 1561.8 us,
about 8% faster). Plain and doc-comment-heavy completion, hover, inlay
hints, and fresh-edit semantic tokens stayed within noise, and the full
suite is green.

## Generic call keys hash the callee identity, not the function type

The shared generic call cache hashed the full callable type on every
lookup. The key already contains the callee node, its container, and the
argument bindings, so the function type only has to separate specialized
callable values; `eql` still compares it exactly. Hashing now walks only
the node, container, and bindings, avoiding a second deep pass over the
same container and binding types on every call.

Global completion on the 200-instantiation file, ABBA interleaved, 21
rounds per run: minima 1548.3/1544.3/1578.7/1548.3 us before and
1515.3/1508.4/1510.5/1514.3 us after (averages 1554.9 us and 1512.1 us,
about 3% faster). Plain and doc-comment-heavy completion, hover,
references, inlay hints, and fresh-edit semantic tokens stayed within
noise, and the full suite is green.

## Shared type-function evaluation results

`resolveFunctionTypeFromCallPrefix` re-evaluates a type function's return
expression after binding the call's arguments. Identical instantiations
(the same `std` container with the same arguments) repeated that
evaluation for every declaration even though the substituted function type
was already shared.

The shared cache entry now also stores the evaluated type when the call
bound nothing beyond the key bindings (no string values, no anytype token
mismatch, no display names) and records the analyser's evaluation mode.
Later identical calls reuse the evaluated type directly; calls with extra
bindings still evaluate on their own. Evaluating the callee resolves
other calls that can grow the cache, so the entry is re-looked-up before
storing instead of keeping a pointer across the evaluation.

Global completion on the 200-instantiation file, ABBA interleaved, 51
rounds per run: minima 1504.4/1498.9/1507.0/1501.4 us before and
1435.8/1438.4/1441.2/1442.3 us after (averages 1502.9 us and 1439.4 us,
about 4% faster). Plain, doc-comment-heavy, and shared-instantiation
completion, hover, references, inlay hints, and fresh-edit semantic
tokens stayed within noise, and the full suite is green.

## Container display strings are shared

Completion label details and hover render container types. A generated
container is reconstructed as its originating type-function call, which
walks the callee's parameters and formats every bound argument. A file
whose functions all reference the same instantiation repeated that
reconstruction per declaration: about 12% of a global completion request
went into formatting the same `AutoHashMapUnmanaged(...)` display.

Container display strings are now cached per request, keyed by the
container's scope, its bindings, and the truncation mode. Containers with
display-only parameter maps and formatting that collects referenced types
(semantic highlighting) keep the direct path.

The shared-instantiation file, ABBA interleaved, 31 rounds per run:
minima 1057.3/1066.6/1050.9/1055.1 us before and 1030.4/1014.1/1017.4/
1019.8 us after (averages 1057.5 us and 1020.4 us, about 3.5% faster).
The 200-instantiation file moved from 1414.2/1445.4 us to 1377.0/
1376.4 us (about 3.7%). Plain and doc-comment-heavy completion, hover,
references, inlay hints, and fresh-edit semantic tokens stayed within
noise, and the full suite is green.

## Reusing the generic visiting set did not pay off

Generic substitution allocated a fresh cycle-detection set per call. A
request-scoped set that is cleared between top-level calls (with a
re-entrancy fallback) measured minima 1410.8/1419.1/1406.5/1424.8 us on
the 200-instantiation file against 1412.3/1407.4/1403.1/1402.0 us before
— no gain, slightly worse within noise. The arena allocation was already
cheap, and the clear plus the guard offset the saved allocations. The
experiment was reverted.

## Lazily cloned call bindings did not pay off

Call specialization cloned the container's value bindings and display
bindings up front. Aliasing the value map to the meta map and cloning
only when a value-only write occurs, plus cloning display bindings on the
first write, measured minima 1018.5/1037.4/1046.5/1023.3 us on the
shared-instantiation file against 1045.5/1014.7/1027.0/1033.3 us before
(no change) and 1410.5/1381.6/1381.3/1416.6 us against
1392.9/1379.2/1387.0/1380.1 us on the 200-instantiation file (slightly
worse within noise). The hot calls start from empty container maps, so
the clones were already free. The experiment was reverted.

Instrumenting the node binding cache showed 93 pages and 253 chunks
allocated per 200-instantiation request, so page zeroing is a small
fraction of the request; the remaining `memset` samples in profiles come
from inlined hash-map growth and allocation, not from page clearing.

## Node binding pages keep a last-page memo

`NodeBindingCache` looked up its `(uri, page)` hash map on every node
resolution and on every insert. Resolution walks neighboring nodes, so
consecutive accesses usually land in the same page. The cache now
remembers the last page key and pointer; a matching key skips the hash
lookup, and inserts skip `getOrPut` as well. Page allocations are stable,
so the memo survives map growth.

The host was under load 12 during the measurement, so the effect is close
to the noise floor: 200-instantiation minima 1464.3/1598.3/1461.3/1464.8
us against 1487.6/1633.7/1496.2/1493.5 us before (101 rounds per run,
about 2% on minima). The change removes a hash lookup per node
resolution and adds a single comparison, so it is kept despite the noisy
measurement. The full suite is green.

## Node resolution keys remember the last document

`nodeResolutionKey` hashed the URI and looked it up in the dense id map
for every resolved node. Resolutions usually stay in one document, so the
analyser now remembers the last `(handle, uri id)` pair and reuses the id
when the handle matches; only the node index is packed into the key.

200-instantiation file, ABBA interleaved, 101 rounds per run: minima
1380.3/1381.7/1379.0/1381.5 us before and 1376.6/1373.3/1371.9/1371.3 us
after (about 0.5%, every run lower). The gain is small but the fast path
is one pointer comparison instead of a URI hash and map lookup. The full
suite is green.

## Node binding caches skip the safe-mode poison fill

In ReleaseSafe, `Allocator.alloc` fills every allocation with `undefined`
(0xAA) so reads of uninitialized memory are caught. The node binding
cache allocates fixed chunks of 16 `?Binding` values (160 bytes each) and
one 128-slot page per touched node range; a 200-instantiation request
creates about 253 chunks and 93 pages, so roughly 700 KB of poison fill
per request even though every slot is written before it can be read.

Chunks and pages are now allocated through `rawAlloc` and released with
`destroy` (the matching `rawFree` pair), which skips the fill; pages are
still zeroed explicitly. A debugger trace of `memset` calls with frame
pointers showed the fill was the dominant allocation cost: the benchmark
profiles attributed 20-30% of request time to `memset` before this
change.

200-instantiation file, ABBA interleaved, 101 rounds per run: minima
1596.3/1672.7/1649.2/1595.6 us before and 1399.7/1495.9/1500.6/1402.8 us
after (about 11% faster; the host was under load 12-14, but every run
improved). Plain completion moved from 334.0/319.9 us to 279.5/288.8 us,
doc-comment-heavy completion from 604.7/599.5 us to 513.6/513.7 us, and
the shared-instantiation file from 1034.8/1045.1 us to 917.5/935.3 us.
Hover, fresh-edit semantic tokens, and inlay hints stayed within noise or
improved slightly. The full suite is green.

Unpoisoning `allocType` as well was measured separately and stayed within
noise under the same load, so only the cache allocations keep the raw
path.

## Scope iterator searches children inline

`EnclosingScopeIterator.next` binary-searched the child scopes through
`std.sort.binarySearch` with a comparator context for every enclosing
level of every identifier lookup. The search is now written inline over
the scope locations, removing the generic comparator call and the context
copy.

200-instantiation file, ABBA interleaved, 101 rounds per run (host load
15, so absolute values are inflated): minima 1563.8/1339.2/1273.5/1397.9
us before and 1397.0/1326.7/1278.6/1285.9 us after (all four pairs lower;
averages 1393.6 us and 1322.1 us). Doc-comment-heavy completion moved
from 573.0/571.4 us to 545.4/545.8 us (about 4.7%); plain completion,
hover, shared-instantiation completion, and inlay hints stayed within
noise. The full suite is green.

## Semantic token buffers keep their capacity

`writeSemanticTokens` reserved `tokens.len * 5` u32 slots, but
`Builder.finish` copied the buffer into an exact-size slice with
`toOwnedSlice`, which reallocates, copies, and (in safe modes) poisons the
freed block. The buffer is request-scoped and fully overwritten, so it is
now allocated through `rawAlloc` and returned with its reserved capacity
instead of being copied.

Doc-comment-heavy semantic tokens after a fresh edit, ABBA interleaved,
51 rounds per run: minima 1915.8/1814.6/1815.4/1890.7 us before and
1731.0/1745.2/1752.3/1751.5 us after (averages 1859.1 us and 1745.0 us,
about 6% faster). Plain semantic tokens moved from 739.1/783.6 us to
688.9/701.4 us (about 8%). Completion and inlay hints stayed within
noise, and the full suite is green.

## Semantic token positions skip UTF-16 decoding for ASCII

`addDirect` converted every token's gap and length through
`indexToPosition`/`locLength`, which decode UTF-8 code points to count
UTF-16 units. Zig sources are almost always ASCII, where one byte is one
UTF-16 unit. The builder now checks both spans for non-ASCII bytes and
derives the delta line/character and the length directly when the client
uses UTF-16; tokens with non-ASCII bytes keep the general path.

Doc-comment-heavy semantic tokens after a fresh edit, ABBA interleaved,
51 rounds per run: minima 1582.4/1584.1/1580.3/1579.7 us before and
1442.5/1452.8/1471.2/1483.0 us after (averages 1581.6 us and 1462.4 us,
about 7.5% faster). Plain semantic tokens moved from 675.1/685.9 us to
644.3/643.9 us (about 5.5%). Completion, hover, and inlay hints stayed
within noise, and the full suite is green.

## Arena ownership and parameter type strings did not pay off

Two follow-ups to the allocation work were measured and reverted.

Enabling the document analysis arena in the benchmark (the mode production
uses for non-libc builds) made the fresh-edit path slower with libc:
`foldingRange` after a fresh edit on the 306 KB file used
5.79/5.92/5.70 s of user time over 1500 rounds against 5.72/5.68/5.19 s
without it. The arena's bulk free does not offset its allocation
behavior with libc, so the current gate in `main.zig` stays, and skipping
the per-slice deinit for arena-owned handles is unmeasurable here and was
reverted.

Caching rendered parameter type strings by structural `Type` equality
measured 899.5/903.8/906.1/909.3 us against 905.4/894.8/896.0/896.3 us on
the shared-instantiation file and was mixed on the 200-instantiation
file. Container display strings are already cached, so the remaining
parameter types are cheap to render and the structural hash cost
dominated. Reverted.

## Function type equality checks pointers first

`Type.Data.eql` walked every parameter and the return type of function
types. Shared specializations reuse the same resolved type value, so equal
signatures share their parameter slice, return-value pointer, and
container pointer. The comparison now returns early when those pointers
and the remaining identity fields match, falling back to the structural
walk otherwise.

200-instantiation file, ABBA interleaved, 51 rounds per run: minima
1421.9/1595.2/1661.1/1482.3/1411.8/1421.6 us before and
1464.4/1471.3/1636.8/1504.8/1387.8/1415.9 us after (averages 1499.0 us
and 1480.2 us). The shared-instantiation file averaged 1130.5 us of
minima before and 1086.5 us after (medians 1264/1323 us to 1136/1132 us).
Plain and doc-comment-heavy completion, fresh semantic tokens, and inlay
hints stayed within noise. The full suite is green.

## Copy-on-write call bindings did not pay off

Instrumentation showed `resolveFunctionTypeFromCallPrefix` cloning the
container's bound parameters 204 times per 200-instantiation request, so
the meta and value binding maps were switched to copy-on-write: borrow the
container's map, clone on the first mirrored write, and give the value
map its own copy only when a value-only binding diverges.

The measured minima were 1212.7/1242.4/1201.0/1204.5 us against
1205.9/1207.5/1212.8/1213.8 us before — no change. The maps hold four
entries and allocate from the request arena, so the clones were already
cheap; the added ownership checks offset any saving. A smaller variant
that only defers the meta-map clone (keeping the value clone eager) was
measured later at 1168.3/1167.2/1156.0/1151.0 us against
1167.7/1155.1/1156.8/1154.0 us — also neutral, and reverted for the same
reason. The remaining `TokenToTypeMap` growth in profiles comes from
container
construction and specialization keys, not from these clones.

## Declaration lookups hash the name once per walk

`lookupSymbolGlobalFromScope` walks the enclosing scopes and looks the
same name up twice per container scope (field and other). Each map probe
hashed the name with `Wyhash.hash(scope_seed, name)`. The lookup context
now accepts a precomputed `Wyhash.hash(0, name)` and mixes it with the
scope and kind seed, and the walk computes it once for the whole lookup.

200-instantiation file, ABBA interleaved, 101 rounds per run (host load
15): minima 1275.4/1236.7/1256.8/1228.6 us before and
1271.1/1239.4/1246.7/1207.3 us after (averages 1249.4 us and 1241.1 us,
about 0.7%; three of four pairs lower). Plain and doc-comment-heavy
completion, shared-instantiation completion, hover, references, and inlay
hints stayed within noise. The full suite is green.

## Error-free container visibility skips the token walk

`declarationIsVisibleAtSourceIndex` computed each var declaration's byte
range before checking the enclosing scope. For container scopes without
parse errors that range is only used by the malformed-source fallback,
which cannot trigger, so error-free files now return before walking the
node's first and last tokens. Documents with parse errors keep the
original ordering.

Doc-comment-heavy completion, ABBA interleaved, 51 rounds per run (host
load 16): minima 598.5/569.4/596.0/635.6 us before and
580.1/554.0/611.9/610.3 us after (averages 599.9 us and 589.1 us, about
1.8%; three of four pairs lower). The 200-instantiation file was mixed
under the same load; plain completion, hover, and inlay hints stayed
within noise. The full suite is green.

## Error-free container scopes skip per-declaration visibility

`collectAllSymbolsAtSourceIndex` checked every declaration's visibility
while gathering global completion symbols. In container scopes of
error-free documents that check always succeeds, so it now skips the
per-declaration call (and its `fullVarDecl` and range work) for those
scopes; documents with parse errors keep the check.

Doc-comment-heavy completion, ABBA interleaved, 51 rounds per run (host
load 18): minima 621.5/567.9/567.1/600.5 us before and
576.6/575.6/589.1/567.2 us after (averages 589.3 us and 577.1 us, about
2%). The 200-instantiation file minima moved from 1561.4/1544.8 us to
1496.4/1440.2 us under the same load; plain completion stayed within
noise. The full suite is green.

## Declaration name slices avoid the tokenizer

`declToCompletion` sliced each declaration's name token with
`Ast.tokenSlice`, which re-runs the tokenizer for identifiers. Plain
identifiers are delimited by symbol characters, so the name is now sliced
directly (escaped identifiers, builtins, and other token kinds keep the
tokenizer path). Label completions use the same helper.

Doc-comment-heavy completion, ABBA interleaved, 501 rounds per run (host
load 15): minima 557.2/576.2/570.0/564.0 us before and
559.6/559.5/552.3/548.9 us after (averages 566.8 us and 555.1 us, about
2%; the two best runs are lower than every run before). The
200-instantiation and plain completion runs were within noise under the
same load. The full suite is green.

## Session totals

ABBA interleaved against the binary from the start of this optimization
pass, 501 rounds per run, minima of two runs per side (host load about
20, so absolute values are inflated; the ratios held in every run):

| workload | before | after | change |
| --- | --- | --- | --- |
| global completion, 200 identical instantiations | 2317.2/2330.9 us | 1056.0/1058.3 us | about -55% |
| global completion, doc-comment-heavy file | 840.5/858.1 us | 498.4/502.3 us | about -41% |
| global completion, plain file | 321.4/343.6 us | 224.4/233.0 us | about -31% |
| semantic tokens after edit, doc-comment-heavy file | 1944.0/1949.2 us | 1057.2/1069.0 us | about -45% |
| semantic tokens after edit, plain file | 862.8/896.8 us | 580.1/628.5 us | about -34% |
| inlay hints after edit, full 2,402-line range | 1424.7/1444.8 us | 870.6/884.1 us | about -39% |
| folding ranges after edit, full 2,402-line range | 209.0/218.2 us | 202.7/210.9 us | about -3% |
| document symbols after edit, plain file | 242.7/253.0 us | 208.3/217.0 us | about -14% |
| document symbols after edit, doc-comment-heavy file | 576.0/583.2 us | 480.6/481.7 us | about -17% |
| hover | 19.3/19.5 us | 18.8/19.1 us | small absolute gain |
| references | mixed | mixed | within noise |

The shared-instantiation row was retired: at its benchmark position the
response is now served from the cross-request completion cache (about
0.7 us) instead of measuring resolution.

The remaining hot spots are the node binding cache store (160 bytes per
resolved node), safe-mode poison fills of std container growth, and the
document refresh that fresh-edit requests pay once per edit. Further
significant gains need architectural work: arena-friendly small maps,
cross-request analysis caches, or incremental parsing.

## Flat innermost-scope search is not possible

Replacing the per-level child-scope binary search in `innermostScopeAtIndex`
with one binary search over all scopes plus a parent walk requires the
global scope array to be sorted by start. A debug assertion added to
`startScope` aborted the analysis suite: `walkWhileNode` appends the
continue-expression scope before the then scope, whose start is the
earlier payload token, so scopes are not globally sorted. The experiment
was reverted.

The existing per-level child-scope binary search in
`EnclosingScopeIterator.next` makes the same sortedness assumption. While
loops with a block continue expression (`while (cond) |x| : (blk: { ... })
{ ... }`) append the continue scope before the then scope and give the
then scope an earlier start, so that child list is unsorted and the two
ranges overlap. Lookups inside the continue block can then descend into
the then scope and miss continue-block locals. This is a pre-existing
correctness issue worth a separate review; it is not changed here because
the fix affects scope lookup semantics rather than performance.

Two further micro-optimizations measured within noise under host load
12-15 and were reverted: memoizing the cimport document check per
completion request, and reserving inlay hint capacity from the number of
nodes in range (the range node list is much larger than the hint count, so
the reservation allocated more than the growth it replaced).

## Remaining candidates

The measured request paths are flat now. The largest remaining items, with
the reason they were not taken in this pass:

- Node binding cache traffic: `Binding` is 160 bytes (`Type` alone is
  152), and every `resolveBindingOfNodeInternal` call returns it by value
  while the cache also stores a copy. Returning pointers into the cache
  would avoid roughly five thousand 160-byte copies per large completion
  request (estimated 1-2%), but the API is shared by the cached and
  uncached paths and the specialization cache can move its entries, so it
  needs a careful refactor.
- Safe-mode poison fills of std container growth (about 8% of a large
  completion request) need arena-friendly small maps for the binding
  tables.
- Fresh-edit requests spend roughly a quarter of their time rebuilding the
  document scope after the edit; incremental parsing or a cross-request
  analysis cache would be required to move that.
- Scope ordering: `walkWhileNode` appends a continue-expression scope
  before the then scope whose range starts at the earlier payload token,
  so child scope lists can be unsorted and overlapping (see above). This
  is a correctness review, not a performance change.

Three further candidates were reviewed and rejected without measuring:

- Deferring `resolveGenericType` and argument resolution for
  non-comptime parameters in `resolveFunctionTypeFromCallPrefix` was
  implemented (including a direct check for bare type parameters bound to
  `type`, which keeps implicitly comptime parameters bound) and measured:
  minima 1181.2/1254.4/1192.4/1189.0 us against
  1223.3/1174.8/1169.2/1214.5 us before, with the suite green. No
  improvement, so it was reverted; the node caches already make those
  resolutions cheap.
- Transferring ownership of the document symbol tree to the store cache
  instead of deep-copying it would save the clone on fresh symbol
  requests, but the tree would have to be built with the store allocator
  and every error path would need to free a partially built tree; the
  current arena build plus clone keeps error handling leak-free.
- Returning pointers from the node binding cache (see above) needs the
  cached and uncached paths to agree on storage lifetime; the comptime
  interpreter path builds bindings without caching, so it would need a
  separate allocation per call, which costs more than the copies it
  removes.
- InternPool lock traffic: a plain-file completion request takes about
  3,000 shared `RwLock` acquisitions on the intern pool, 2,047 of them in
  `InternPool.typeOf` (queries are spread across `Type.fromIP`,
  coercion, and binding resolution rather than one hot caller). Locking
  is roughly 7% of the request's samples. A request-scoped or thread-local
  memo for `typeOf` was considered but a hash/direct-map probe costs about
  as much as the uncontended shared lock it would replace, and a
  thread-local memo would need a pool identity to survive address reuse
  between pools in tests. Making the pool's item arrays stable enough for
  lock-free reads would be the real fix, but that is a storage redesign.

## Thread-local caches for intern pool queries

`InternPool.typeOf` and `InternPool.zigTypeTag` take the pool's shared
`RwLock` on every call; a plain-file completion request performs about
3,000 such acquisitions, 2,047 of them in `typeOf`. Interned item entries
are immutable once created, so both queries now consult a per-thread
64-entry direct-mapped cache before locking. Each entry stores the pool's
new `serial`, so a pool created later at the same address cannot hit stale
results.

Plain completion, ABBA interleaved, 501 rounds per run: minima
246.5/247.3/247.5/247.0 us before and 234.6/243.0/236.0/243.8 us after
(averages 247.1 us and 239.4 us, about 3%; every run and every median was
lower). Doc-comment-heavy completion moved from 503.6/490.3 us to
478.3/483.7 us (about 2.8%), and simple semantic tokens after an edit from
645.5/641.3 us to 620.4/622.2 us (about 3.5%). The 200-instantiation
file, doc-comment-heavy semantic tokens, shared-instantiation completion,
inlay hints, and hover stayed within noise or improved slightly. The full
suite is green.

## Document scopes reserve capacity from the declaration estimate

`DocumentScope.initWithDeclarationCapacity` pre-sized the declaration and
lookup containers but let the scope list grow from empty. Every
declaration generally introduces a scope or block, so the scope list now
reserves the same estimated capacity. On fresh-edit completion the scope
walk allocates and copies fewer times.

The 200-instantiation file after an edit, ABBA interleaved, 201 rounds per
run: minima 1387.9/1363.3/1365.6/1360.7 us before and
1369.1/1340.1/1333.6/1343.4 us after (averages 1369.4 us and 1346.6 us,
about 1.7%). The doc-comment-heavy file after an edit moved from
752.7/750.2 us to 728.4/725.7 us (about 3.2%). Non-fresh completion, plain
completion, and fresh semantic tokens stayed within noise. The full suite
is green.


## Enclosing-scope child fast path did not clear the bar

`EnclosingScopeIterator.next` already searches child scopes inline, but
still entered the loop for scopes with zero or one child. A direct 0/1
check was implemented and measured. The 200-instantiation file, ABBA
interleaved, 501 rounds per run: minima 1174.1/1176.3 us before and
1170.6/1171.8 us after (about 0.3%), and after an edit
1356.8/1356.9 us before against 1357.8/1360.7 us after (neutral). Plain
completion and the doc-comment-heavy file stayed within noise. Below the
0.5% bar, so the variant was reverted.

## Semantic tokens scan the source for ASCII once

The per-token fast path in `Builder.addDirect` checked `isAscii` on both the
gap since the previous token and the token text before deriving positions
directly. Together those checks walked every source byte twice per request.
The builder now scans the whole source once, with a vectorized high-bit
check, and stores the result: ASCII sources take the direct position math
for every token, non-ASCII sources keep the decoding path.

Post-edit `semanticTokens/full` on the doc-comment-heavy file, ABBA
interleaved, 501 rounds per run: minima 1431.0/1435.6 us before and
1330.4/1363.7 us after (about 5.5%; medians 1720.0/1762.5 us and
1626.3/1629.5 us). The 966-line file moved from 630.7/682.7 us to
611.5/645.7 us under a noisy host. Completion is unaffected (it does not
use this builder). The full suite is green.

## Comment bodies jump to the next newline

`Builder.handleComments` walked comment bytes one at a time to find the
comment end. The scan now uses the vectorized `std.mem.findScalarPos` for
the next newline, so long doc comments are skipped in blocks.

Post-edit `semanticTokens/full` on the doc-comment-heavy file, ABBA
interleaved, 501 rounds per run: minima 1338.9/1340.8 us before and
1304.6/1312.1 us after (about 2.3%). The 966-line code file stayed within
noise. The full suite is green.

## Binding keys mix the URI hash without Wyhash

`TokenWithHandle.Context.hash` built a Wyhash state for every binding map
lookup; the key is only a token index plus the URI's cached hash. It now
mixes those two values with a short splitmix-style finalizer, and
`TokenWithHandle.eql` returns early when both tokens come from the same
document handle instead of comparing URI strings.

The 200-instantiation file, ABBA interleaved, 501 rounds per run, two
rounds: minima 1172.0/1166.7 us and 1157.0/1154.7 us before against
1144.2/1145.0 us and 1129.9/1128.6 us after (about 2.2% both times;
medians 1270.6/1223.7 and 1225.4/1200.1 us against 1388.3/1207.3 and
1200.0/1160.1 us). Post-edit semantic tokens on the doc-comment-heavy
file moved from 1307.5/1328.5 us to 1289.5/1307.8 us (about 1.4%). The
full suite is green.

## Symbol lookups reuse the last innermost scope

`lookupSymbolGlobal` walked down from the root scope for every identifier
to find the innermost scope. The analyser now remembers the last answer
and, while the next identifier stays inside that scope and no child scope
contains it, descends only one level instead of walking from the root.

Post-edit `semanticTokens/full`, ABBA interleaved, 501 rounds per run:
minima 616.9/616.6 us before and 595.8/601.8 us after on the 966-line file
(about 2.5%), and 1332.0/1364.6 us before against 1298.9/1313.8 us after
on the doc-comment-heavy file (about 2.5%). The 200-instantiation
completion file moved from 1165.8/1217.7 us to 1145.1/1153.6 us; plain
completion stayed within noise. The full suite is green.

## Static modifier checks reuse the scope memo

`DeclWithHandle.isStatic` walked down from the root scope for every var
declaration to ask whether the innermost scope is a container. It now
takes the analyser and uses the same memoized innermost-scope lookup as
symbol resolution, so repeated references to one declaration reuse the
answer.

Post-edit `semanticTokens/full`, ABBA interleaved, 501 rounds per run: on
the doc-comment-heavy file minima moved from 1379.0/1351.6 us to
1345.3/1305.3 us (about 2.5-3%), and on the plain file from 651.6/633.7 us
to 621.8/631.6 us (smaller, noisy host). The 200-instantiation completion
file moved from 1166.5/1206.8 us to 1151.7/1155.4 us. The full suite is
green.

## Constness reads the main token directly

`DeclWithHandle.isConst` parsed the full var declaration to find its
`const`/`var` keyword, but the AST already stores that keyword as the
declaration node's main token. The check is now two array reads.

The 200-instantiation completion file, ABBA interleaved, 501 rounds per
run: minima 1130.5/1129.8 us before and 1110.6/1109.8 us after (about
1.7%; medians 1174.5/1171.9 us and 1164.7/1160.3 us). Post-edit semantic
tokens moved from 583.0/591.5 us to 574.3/581.3 us on the plain file and
from 1261.9/1288.4 us to 1244.8/1260.3 us on the doc-comment-heavy file
(about 1.5%). The full suite is green.

## Multi-entry node cache page memo did not clear the bar

The node binding cache keeps the most recently used 128-node page to skip
its `(uri, page)` hash map. A four-entry recent-page memo was measured to
catch alternating page access: the 200-instantiation file moved from
1111.0/1110.9 us to 1107.9/1108.5 us (about 0.3%) and plain completion
stayed within noise. Below the 0.5% bar, so the variant was reverted.

## Scope lists reserve half of the declaration estimate

`initWithDeclarationCapacity` reserved the scope list at the declaration
estimate. MultiArrayLists grow by `capacity + capacity/2`, so that
reservation allocated about 1.5x the estimate, and scopes are far rarer
than declarations (parameters and fields share their container's scope:
363 scopes for 963 declarations on the plain file, 1081 for 2521 on the
doc-comment file). Reserving half keeps the list from growing for typical
files while filling fewer unused slots.

Post-edit `semanticTokens/full`, ABBA interleaved, 501 rounds per run,
two rounds per fixture: the doc-comment file moved from 1297.3/1253.5 us
and 1389.5/1385.9 us to 1204.0/1219.6 us and 1324.2/1359.6 us (about
3-4%, every pair lower); the plain file moved from 581.1/577.7 us and
589.5/672.0 us to 567.5/573.7 us and 661.5/665.6 us. The
200-instantiation file after an edit moved from 1299.0/1328.8 us to
1285.6/1289.6 us in the clean round. The full suite is green.

## Inlay hints keep their list inline and double precisely

The inlay hint builder appended to a fresh arena `ArrayList`, so large
ranges paid `ArrayList`'s 1.5x growth several times: each growth fills the
new array before copying, and the full 2,402-line range produces 1,601
hints from 7,214 nodes. The builder now starts with a 64-entry inline
buffer (most files never allocate) and doubles with
`ensureTotalCapacityPrecise`, which fills fewer unused slots.

`inlayHint` over the full 2,402-line range after an edit, ABBA
interleaved, 501 rounds per run: minima 1227.5/1239.1 us before and
1156.9/1167.5 us after (about 5.7%); the plain 966-line file moved from
384.9/369.1 us to 362.1/346.2 us (about 6%). Without an edit the range
moved from 1019.2/1031.5 us to 952.8/1014.8 us. Against the binary from
the start of this optimization pass the post-edit range moved from
1343.7/1354.8 us to 1185.8/1201.6 us (about 12%). The full suite is
green.

## Inlay hint labels are concatenated, not formatted

Each hint built its label and tooltip through `std.fmt.allocPrint`, whose
format machinery costs more than the few-byte copies involved. The four
sites now use `std.mem.concat` with literal prefixes and suffixes.

`inlayHint` over the full 2,402-line range after an edit, ABBA
interleaved, 501 rounds per run: minima 1142.9/1147.3 us before and
1133.3/1127.6 us after (about 1.3%); the plain 966-line file moved from
340.0/340.3 us to 334.8/339.5 us. The full suite is green.

## Single concrete types skip the conditional type set

`Type.getAllTypesWithHandles` always built a deduplicating `ArraySet` and
returned its keys, even when the type is a single concrete type. The
smallest set allocation is much larger than one `Type`, and inlay hints
call this for every receiver and callee. Non-conditional types now return
a one-element arena slice directly; conditional types and comptime values
keep the set path.

`inlayHint` over the full 2,402-line range after an edit, ABBA
interleaved, 501 rounds per run: minima 1141.5/1214.4 us before and
1038.6/1092.2 us after (about 9%); the plain 966-line file stayed within
noise (340.3 us best case). The 200-instantiation completion file was
neutral in a reverse-order rerun. The full suite is green.

## Converted inlay hints skip the poison fill

The final `[]types.InlayHint` response array was allocated with the
general allocator, which fills every slot with the safe-mode poison
before the conversion loop overwrites all fields. The array now comes
from `rawAlloc`, guarded by the fact that the loop writes every field.

`inlayHint` over the full 2,402-line range after an edit, ABBA
interleaved, 501 rounds per run: minima 1123.8/1102.7 us before and
1016.1/1009.4 us after (about 9%); the plain 966-line file moved from
338.0/340.8 us to 326.6/330.7 us (about 3%). The 200-instantiation
completion file was neutral in a rerun. The full suite is green.

## The inlay hint list grows without the poison fill

The hint list still paid the safe-mode poison pass on every growth. It
now grows by doubling through `Analyser.allocUninitialized` and copies
the live prefix, matching the completion list's growth. The 64-entry
inline buffer still covers small files.

`inlayHint` over the full 2,402-line range after an edit, ABBA
interleaved, 501 rounds per run: minima 940.2/933.8 us before and
823.1/827.7 us after (about 12%); the plain 966-line file stayed within
noise because its hints fit the inline buffer. The full suite is green.

## Document symbol cache copies skip the poison fill

`cloneDocumentSymbols` deep-copies a symbol tree into the store cache
with `allocator.dupe`, which fills the destination with the safe-mode
poison before the memcpy overwrites it. The copy now uses
`allocUninitialized` and a memcpy, and the matching free uses `rawFree`
(skipping empty arrays, which were never allocated).

Post-edit `documentSymbol`, ABBA interleaved, 501 rounds per run: the
plain 966-line file moved from 252.2/241.3 us to 229.4/228.9 us (about
5%); the 2,402-line file moved from 246.7/253.4 us to 243.3/243.4 us.
The full suite is green.

## Semantic token cache copies skip the poison fill

`putCachedSemanticTokens` duplicated the token buffer into the store
cache with the general allocator, which fills the destination before the
memcpy overwrites it; clearing the cache also poisoned every freed
buffer. Cache copies now use `allocUninitialized` and the matching free
uses `rawFree`.

Post-edit `semanticTokens/full` on the doc-comment-heavy file, ABBA
interleaved, 501 rounds per run, two rounds: minima 1287.0/1321.3 us and
1248.8/1231.3 us before against 1255.8/1304.5 us and 1174.2/1200.0 us
after (about 2-4%). The plain file moved from 567.5/607.7 us to
553.4/640.0 us in a noisy round. The full suite is green.

## Doc comment locations jump to the newline

`offsets.tokenToLoc` re-tokenized every token without a fixed lexeme to
find its end. Doc comments have no lexeme, so folding ranges and
document symbols re-tokenized each doc comment just to learn where the
line ends. Doc comment tokens now end at the next newline directly
(trimming a `\r` before it), which is exactly what the tokenizer reports.

Post-edit `foldingRange` on the doc-comment-heavy file, ABBA
interleaved, 501 rounds per run: minima 285.6/287.2 us before and
242.0/243.9 us after (about 15%); the code-heavy 2,402-line file stayed
within noise. Post-edit `documentSymbol` on the doc-comment file moved
from 497.0/513.6 us to 464.1/462.6 us (about 8%), and semantic tokens
from 1201.1/1190.4 us to 1168.4/1197.3 us. The full suite is green.

## Arena-owned structures are not freed one list at a time

When a document is large enough for the analysis arena (64 KiB or more),
the tree, document scope, and trigram store all live in that arena. The
handle deinit still freed each of their lists first, and `Allocator.free`
runs the safe-mode poison pass before the arena's no-op free, so every
edit poisoned the same bytes twice before the arena's bulk deinit. The
per-list frees are now skipped when the arena owns the memory.

The benchmark server does not enable the analysis arena (production
builds use the page allocator as its backing), so this was measured with
a temporary harness that sets `document_arena_backing_allocator`, ABBA
interleaved, 501 rounds per run: `didChange` on the doc-comment-heavy
134 KiB file moved from 503.0/503.9 us to 417.5/415.1 us (about 17%).
Files below the arena threshold are unchanged. The new `didChange`
benchmark mode times the edit notification itself.

## The document source is freed without the poison pass

`Handle.deinit` released the whole document source with `Allocator.free`,
which runs the safe-mode poison pass over every byte before the free. The
buffer is allocated as a sentinel-terminated `u8` slice by both the
`didChange` duplication and `readFileAlloc`, so it is now released with
`rawFree` over the same byte range.

`didChange` after an edit, ABBA interleaved, 501 rounds per run: the
doc-comment-heavy file moved from 528.0/500.3 us to 496.5/486.7 us, and
the plain 966-line file from 190.4/184.4 us to 176.1/176.9 us (about
5%). The full suite is green.

## Skipping the scope shrink with an active arena did not measure

With an active arena, `DocumentScope.shrinkToFit` allocates a second copy
while the original stays in the arena until it dies. Skipping the shrink
for arena-backed scopes was measured with the arena-enabled harness:
post-edit `semanticTokens/full` on the doc-comment-heavy file stayed
within noise (one round slightly better, one slightly worse), so the
variant was reverted. The per-list deinit skip is the measured arena
win.

## Document scope lists are pre-sized without the poison fill

`initWithDeclarationCapacity` pre-sized the declaration and scope lists
with the general allocator, which fills every slot with the safe-mode
poison before the walk writes them. Both lists are now allocated with
`rawAlloc` at the capacity `ensureTotalCapacity` would have grown to, and
the declaration estimate is doubled: the sampled density undercounts
function parameters (512 estimated against 963 declarations on the plain
file), so the raw capacity removes the growth reallocation that used to
follow.

Post-edit `semanticTokens/full`, ABBA interleaved, 501 rounds per run: the
plain file moved from 551.3/547.0 us to 533.0/532.4 us (about 3%) and the
doc-comment-heavy file from 1185.7/1183.6 us to 1149.3/1148.0 us (about
3%). Post-edit completion on the 200-instantiation file moved from
1285.3/1283.1 us to 1263.7/1271.9 us, and inlay hints on the 2,402-line
file from 836.7/834.1 us to 819.3/813.1 us. The full suite is green.

## Declaration lookup entries are pre-sized raw as well

The declaration lookup map still grew through the general allocator when
the scope was built, and its entries were poison-filled and rehashed once
the sampled estimate proved low. The map's entry list is now pre-sized
with the same unpoisoned helper at twice the declaration estimate, so the
header is sized once and the entries are never rehashed.

Post-edit `semanticTokens/full`, ABBA interleaved, 501 rounds per run, two
rounds on the doc-comment file: minima 1147.8/1161.5 us and 1154.8/1156.4
us before against 1148.9/1138.9 us and 1144.2/1143.0 us after (about 1%);
the plain file moved from 537.8/533.0 us to 524.8/521.5 us (about 2%).
Post-edit completion on the 200-instantiation file moved from
1268.5/1269.7 us to 1238.9/1244.3 us (about 2%). The full suite is green.

## Folding range cache copies skip the poison fill

`putCachedFoldingRanges` duplicated the range list with the general
allocator, and clearing the cache poisoned every freed buffer. Cache
copies now use `allocUninitialized` and `rawFree`, matching the document
symbol and semantic token caches.

Post-edit `foldingRange`, ABBA interleaved, 501 rounds per run: the
2,402-line file moved from 198.8/198.0 us to 185.8/186.5 us (about 6%)
and the doc-comment-heavy file from 252.7/253.8 us to 247.6/250.6 us.
The full suite is green.

## Function scopes record whether any parameter can bind comptime values

`innermostContainer` parsed every enclosing function's prototype and
iterated its parameters on each call, even though only implicit (`type`)
or explicit `comptime` parameters can contribute bindings. The document
scope build already iterates those parameters, so it now records a
`has_comptime_params` bit on the scope, and the container walk skips
prototype parsing for functions without one (unless binding maps are
active).

Post-edit `semanticTokens/full` on the doc-comment-heavy file, ABBA
interleaved, 501 rounds per run: minima 1152.3/1149.6 us before and
1108.5/1099.5 us after (about 4%). Post-edit completion on the
200-instantiation file moved from 1239.3/1259.7 us to 1218.0/1222.1 us;
inlay hints and the plain file stayed within noise. The full suite is
green.

## Deriving function name tokens directly did not measure

`Declaration.nameToken` parsed the full function prototype to read its
name token, which is always the identifier right after the `fn` keyword.
Replacing the parse with `mainToken + 1` was measured on the
doc-comment-heavy semantic token request and the 200-instantiation
completion request: both stayed within noise, so the variant was
reverted.

## Container lookups walk up from the memoized innermost scope

`innermostContainer` always walked down from the root scope, parsing
enclosing function prototypes on the way. When no binding maps are
active, it now starts from the memoized innermost scope and walks parent
links instead: the first container found is the innermost container, and
the result carries no parameters unless an enclosing function (above that
container) records comptime-capable parameters. The down-walk remains as
the fallback.

Post-edit `semanticTokens/full`, ABBA interleaved, 501 rounds per run: the
plain file moved from 597.5/599.0 us to 554.0/535.7 us (about 8%) and the
doc-comment-heavy file from 1105.7/1111.3 us to 1084.2/1079.0 us (about
2.5%). Inlay hints and the 200-instantiation file stayed within noise (the
instantiation file falls back because its enclosing functions have
comptime parameters). The full suite is green.

## Compact number literal cache values did not measure

Storing `(type, value)` intern-pool indexes instead of a full `Type` in
the number literal cache shrinks each map entry about five times and
should cut the growth fills. Two ABBA rounds on the plain semantic token
request showed mixed minima (medians favored the variant) without a
clear gain, so the variant was reverted.

## Handle pointer fast paths in equality checks did not measure

Adding `a.handle == b.handle` short-circuits to `ScopeWithHandle`,
`NodeWithHandle`, and `DeclWithHandle` equality (the same pattern as
`TokenWithHandle`) stayed within noise on the 200-instantiation
completion and doc-comment semantic token requests, so the variant was
reverted.

## Document scope lookups skip the lazy mutex

`Handle.getDocumentScope` goes through the lazy resource's mutex on every
call. A plain semantic token request performs about 1,800 such lookups
(measured with a temporary counter), and each pays an uncontended
lock/unlock pair. The handle now keeps the resolved scope pointer in an
atomic (acquire/release), cleared whenever the tree is replaced, so
repeated lookups are a single load.

Post-edit `semanticTokens/full` on the plain file, ABBA interleaved, 501
rounds per run: minima 500.0/499.3 us before and 488.8/491.1 us after
(about 2%); a second round under higher host load was mixed. Plain
completion (about 240 lookups per request) stayed within noise. The full
suite is green.

## Assume-capacity token buffer appends did not measure

The semantic token buffer is pre-reserved from the AST token count, but
appending through `appendSlice` also covers trivia comments past that
reservation. Adding an `appendSliceAssumeCapacity` fast path for the
reserved case stayed within noise on the plain file, so it was reverted.

## Reading cached types in place did not measure

Reading `.type` directly from the node cache slot on a hit (instead of
copying the binding out of the cache) adds a condition check to every
type resolution. On the 200-instantiation completion file the minima were
2% higher with the variant (medians lower), so it was reverted.

## Semantic token positions advance a line cursor

The ASCII position fast path scanned the gap between the previous token
start and the current one to count newlines and the final column. For
full-document requests that is one scalar pass over the whole source. The
builder now takes the handle's cached line-start index (only for ASCII
sources) and advances a line cursor instead: the position math becomes a
few comparisons per token, and the line index is shared with the other
features that already build it.

Post-edit `semanticTokens/full` on the doc-comment-heavy file, ABBA
interleaved, 501 rounds per run: minima 1092.4/1092.6 us before and
1071.1/1076.6 us after (about 1.7%). The plain file stayed within noise
because its line index build offsets the shorter scan. The full suite is
green.

## Reusing the identifier token location did not measure

`writeIdentifier` scanned each identifier once for its name slice and
again when the token was emitted. A one-entry token-location memo in the
builder was meant to run the scan once; on the plain semantic token
request it was not faster (minima slightly higher in two noisy rounds),
so it was reverted.

## Document symbol positions skip the sort

`convertSymbols` emitted four position mappings per symbol in
breadth-first order, then sorted all of them by source index before the
incremental position pass (about 4,000 entries on the doc-comment file).
The mappings are now emitted in a source-ordered depth-first walk (range
start, selection, children, range end), which is already sorted for
well-formed trees; the `isSorted` check and sort remain as the fallback
for malformed input. Each symbol records its flat output index during the
breadth-first slot assignment so the walk can fill the right slots.

Post-edit `documentSymbol`, ABBA interleaved, 501 rounds per run: the
doc-comment-heavy file moved from 533.3/516.8 us to 478.1/481.5 us (about
7%) and the plain file from 229.5/220.9 us to 212.5/220.0 us. The full
suite is green.

## Document symbol positions use the line index for ASCII sources

After the mappings became source-ordered, the position pass still scanned
the gaps between them with `advancePosition`. For ASCII sources the
handle's cached line index now advances a line cursor instead (the same
approach as semantic tokens), falling back to `advancePosition` for
non-ASCII sources. `offsets.isAscii` is shared with the semantic token
builder.

Post-edit `documentSymbol`, ABBA interleaved, 501 rounds per run: the
plain file moved from 216.0/210.7 us to 208.2/203.8 us (about 3.5%) and
the doc-comment-heavy file from 437.8/434.4 us to 431.9/426.7 us (about
1.5%, one noisy round mixed). The full suite is green.

## Folding range positions stay on `advancePosition`

Threading the line index into the folding range conversion (same cursor
approach as document symbols) did not measure: the 2,402-line file was
slightly slower (179.2/175.0 us before against 181.9/180.9 us after) and
the doc-comment file was neutral, because building the line index costs
more than the short scan it replaces. Reverted.

## Inlay hint positions use the line index for ASCII sources

`convertInlayHints` walked the gaps between sorted hints with
`advancePosition`. Like semantic tokens and document symbols, it now
advances a line cursor over the handle's cached line index when the
source is ASCII, falling back to `advancePosition` otherwise.

`inlayHint` after an edit, ABBA interleaved, 501 rounds per run: the
2,402-line file moved from 923.4/897.1 us to 902.2/900.3 us and the
doc-comment-heavy file from 970.8/998.1 us to 946.5/965.9 us (about 2-3%).
The full suite is green.

## Count-then-allocate line starts did not measure

Building the line index by counting newlines first (one vectorized pass)
and then filling an exact-size array was meant to avoid the list's growth
copies. On the doc-comment file it was neutral or slower for both semantic
tokens and document symbols, because the per-newline `indexOfScalarPos`
calls dominate, so the variant was reverted.

## Benchmark coverage for document highlights and selection ranges

The bench server now also accepts `documentHighlight` and `selectionRange`
so those request paths can be measured. `documentHighlight` after an edit
measures 84.3 us on the plain file and 229.0 us on the doc-comment file;
profiling shows both are dominated by the shared lazy document scope
build (the highlight walk itself is small). `selectionRange` is about
3.5 us on both files. No separate optimization target was found.

## Named function signatures compare by shared pointers

`Type.Data.eql` short-circuited function signatures only for anonymous
functions (`name == null`), so named functions always walked their
parameters, return value, and container type. Callee types are cached by
declaration node, so two calls to the same generic function share the
parameter array, return value, and container pointers; instrumenting the
200-instantiation completion request showed all 1,672 named-function
comparisons hit the pointer fast path once it also compares the function
identity (node, token, URI). The fast path now covers named functions too.

The 200-instantiation completion file, ABBA interleaved, 501 rounds per
run: minima 1069.4/1065.8 us before and 1044.3/1037.5 us after (about
2.5%). Post-edit semantic tokens on the doc-comment file stayed within
noise. The full suite is green.

## The cimport check parses each document name once

`declToCompletion` parsed `std.Io.Dir.path.basename` of the declaration's
document URI for every item, which on a wide completion list re-walks the
same path a thousand times. The builder now remembers the last handle and
its cimport verdict.

Post-edit completion, ABBA interleaved, 501 rounds per run: the plain file
moved from 223.7/223.6 us to 219.5/220.1 us (about 1.7%) and the
doc-comment-heavy file from 445.7/449.4 us to 441.6/442.8 us (about 1.3%).
The full suite is green.

## Stack buffer for parameter tokens did not measure

Keeping the per-call parameter token list on the stack for functions with
up to eight parameters was meant to avoid the scratch allocation. On the
200-instantiation completion file the minima were about 1% higher, so the
variant was reverted.

## Inlining the binding wrapper did not measure

Marking `resolveBindingOfNode` as `inline` (removing the call frame and
its tracy zone) was neutral or slightly worse on both the
200-instantiation and doc-comment completion files, so the variant was
reverted.

## Function name tokens are read from the main token

`Declaration.nameToken` parsed the full function prototype to find the
name token, which is always the identifier right after the `fn` keyword.
The earlier attempt measured semantic tokens and the instantiation file
(noise); on wide completion lists with many functions it pays off:

Post-edit completion on the doc-comment-heavy file, ABBA interleaved, 501
rounds per run: minima 507.9/505.6 us before and 494.2/491.8 us after
(about 2.7%); document symbols on the same file moved from 482.4/472.0 us
to 476.8/456.0 us. Semantic tokens improved slightly (1242.7/1243.0 us to
1231.0/1232.5 us) and the plain file stayed within noise. The full suite
is green.

## Line starts are built in one vectorized pass

The line index called `indexOfScalarPos` once per line; each call pays the
SIMD setup, and a doc-comment-heavy file has thousands of lines. It now
walks the source in vector blocks, turns each block's newline comparison
into a bitmask, and appends the set bits. A standalone microbenchmark over
the same inputs (identical output, verified) measures 12 us -> 7 us for
the 2,163-line doc-comment file and 5 us -> 2 us for the 967-line plain
file. End-to-end the change is below the noise floor of the host, but it
is a strict reduction of work on every fresh request that builds the
index (semantic tokens, document symbols, inlay hints).

## A 32-byte vector threshold for advancePosition did not measure

Lowering the vectorized `advancePosition` threshold from 64 to 32 bytes
(the gap size typical of folding-range mappings) was neutral or slower on
both folding-range files, so the threshold was left at 64.

## Alias checks read simple declarations without parsing them

`resolveVarDeclAlias` parsed every var declaration with `fullVarDecl` to
find its initializer, even though the `const`/`var` keyword is the node's
main token and `simple_var_decl` stores its initializer directly in the
node data. The check now reads those two fields without the parse.

Post-edit completion, ABBA interleaved, 501 rounds per run: the
doc-comment-heavy file moved from 550.6/553.9 us to 542.2/523.3 us and the
200-instantiation file from 1479.8/1461.3 us to 1423.7/1444.2 us (about
2-4% under a noisy host; every pair was lower). The full suite is green.

## Simple variable types resolve without parsing the declaration

`resolveTypeOfNodeUncached` parsed every variable declaration with
`fullVarDecl` to read its `const`/`var` keyword, type node, and
initializer. For `simple_var_decl` those are the main token and the two
optional nodes in the node data, so the common case now reads them
directly; global, local, and aligned declarations keep the full parse.

Post-edit completion, ABBA interleaved, 501 rounds per run: the
doc-comment-heavy file moved from 487.4/497.4 us to 471.7/481.9 us (about
3%) and the 200-instantiation file from 1359.6/1249.8 us to
1197.8/1191.8 us (about 4-5% against the lower baseline run). The full
suite is green.

## Simple variable declarations still carry modifier tokens

Skipping `fullVarDecl` in the semantic token writer broke `threadlocal
var` and `comptime var`: the parser tags those as `simple_var_decl` while
still storing the modifier token (and scanning backward for visibility
and threadlocal keywords), so the fast path only applies to reads of the
main token, type node, and initializer (the constness check, alias check,
and type resolution). The writer keeps the full parse; the attempt was
reverted.

## Scope declarations read the name from the main token

The document scope builder parsed each variable declaration with
`fullVarDecl` just to find its name token. The main token is the
`const`/`var` keyword and the name follows it directly, so both walker
sites now compute `mainToken + 1` without the parse.

Post-edit `semanticTokens/full` on the doc-comment-heavy file, ABBA
interleaved, 501 rounds per run: minima 1416.6/1349.3 us before and
1372.3/1289.2 us after (about 2-4%). A later rerun with the CPU-time timer
(load average above 20) could not distinguish the two revisions
(1420.6 us before, 1427.9 us after across four runs each), so the gain is
below that metric's resolution; the change is a strict reduction in work and
the full suite is green. Fresh completion on the
200-instantiation file was mixed under a noisy host (a reverse-order
rerun favored the change).

## Scope lists are sized from sampled scope tags

The document scope pre-sized its scope list at half the declaration
estimate. That holds for declaration-heavy files, but block-heavy files
have more scopes than declarations: the 2,402-line call fixture builds
1,603 scopes from 804 declarations, so the list always grew once. A
`MultiArrayList` growth fills the entire new capacity with the safe-mode
poison pattern (about 100 KB here) before copying the live elements, which
dominated the scope-build memset.

The capacity sampler now also counts the tags that open scopes (blocks,
functions, containers, and the control-flow nodes whose bodies get their
own scope) and extrapolates them like the declaration count. A dedicated
`initWithCapacities` entry point takes the two estimates independently;
`initWithDeclarationCapacity` keeps the old half-declaration behavior for
other callers.

Post-edit `inlayHint` over the full 2,402-line range, ABBA interleaved,
501 rounds per run, CPU-time timer, two cycles: minima 808.6/878.7/820.8/
825.4 us before and 788.9/851.1/785.0/787.3 us after (about 3-4% on the
means; one after-run was above one before-run). Post-edit
`semanticTokens/full` on the doc-comment file was within noise across
three interleaved pairs (1427.0 us before, 1431.3 us after), as was plain
completion and plain semantic tokens. The full suite is green.

## Identifier name slices skip the scan did not pay off

`identifierTokenToNameLoc` scans the identifier characters with
`isSymbolChar` even though a plain identifier token already carries its
length. Returning the token slice directly for non-`@` tokens (escaped and
builtin identifiers still scan) was intended to remove the per-reference
scan from `writeIdentifier`.

Post-edit `semanticTokens/full` on the plain file, interleaved 501-round
runs: minima averaged 640.7 us before and 653.7 us after across five
pairs, with individual runs ranging 603.6-657.2 and 614.5-680.6. The
difference is inside the host noise and leans negative, so the variant was
reverted.

## Scope member names come from the main token

The scope builder called `fullFnProto` for every function member and
`fullContainerField` for every field member only to learn the declaration
name. Every function tag stores the `fn` keyword as its main token and a
named function's name follows it, while a named container field is an
identifier followed by a colon; tuple-like fields in non-struct containers
still fall back to checking whether the type expression is a bare
identifier (the old `convertToNonTupleLike` behavior).

CPU-time timer, 501 rounds per run, interleaved pairs:

| workload | before | after | change |
| --- | --- | --- | --- |
| inlay hints, full 2,402-line range, five pairs | 714.5 us mean min | 687.0 us mean min | about -3.8% |
| semantic tokens, doc-comment file, two pairs | 1070.0 us | 1035.0 us | about -3.3% |
| document symbols, doc-comment file, two pairs | 437.2 us | 423.9 us | about -3.0% |
| plain completion, two pairs | 294.0 us | 284.3 us | about -3.3% |

Every after-run minimum was below its paired before-run minimum except one
overlap in the first inlay pair. The full suite is green.

## Inlay hints are cached per version and range

Semantic tokens, completion, document symbols, and folding ranges all had
cross-request result caches, so a repeated request on an unchanged
document returned in about 0.2 us. Inlay hints recomputed everything:
a repeat request over a 200-line viewport took 99.1 us and the full
2,402-line range took 542.0 us.

The store now keeps deep copies keyed by source hash, analysis
generation, encoding, markup kind, and the requested range. Label and
tooltip strings are packed into one backing block per entry so a failed
allocation cannot leave arena pointers in the cache, and the free path is
raw. Entries above 512 hints are not cached: copying a whole-document
result cost about 7% of the fresh request, while viewport results copy in
microseconds.

Repeat `inlayHint` over a 200-line viewport without an edit: 99.1 us to
0.33 us. The fresh path stayed within noise in both orders (six
interleaved 501-round pairs, 246.1 vs 254.5 us forward and 249.2 vs
251.6 us reversed), and the full-range fresh path was unchanged. The
deep-copy unit test releases its arena before inspecting the copy to
prove no cached pointer borrows request memory. The full suite is green.

## Range semantic tokens are cached per viewport

`textDocument/semanticTokens/range` had no cross-request cache, so clients
that request the visible viewport re-tokenized and re-resolved it on
every scroll. The result is now cached with the inlay hint key shape:
source hash, analysis generation, encoding, the partial/overlapping
flags, and the requested range.

Repeat `semanticTokens/range` over lines 0-200 of the doc-comment file
without an edit: 159.1 us to 0.75 us. The fresh path stayed within noise
(minima 365.6 us before and 374.6 us after across five interleaved
pairs; medians +0.6%), because each miss copies the encoded viewport
payload into the store. The benchmark tool gained a
`semanticTokensRange` method that uses the `line`/`character` arguments
as the range end. The full suite is green.

## Edits tokenize into an unpoisoned buffer

`Ast.parse` pre-sizes the token array to one eighth of the source size
and `Allocator.alloc` fills that whole buffer with the safe-mode poison
pattern before the tokenizer writes every slot. `parseTree` now runs the
tokenizer into a raw allocation grown by
`multi_array_list.ensureTotalCapacityUnpoisoned`, shrinks it in place,
and passes the exact-size slice to `Ast.parseTokens`.

`didChange` timing, CPU-time timer, 501 rounds per run, interleaved
pairs: the doc-comment file moved from 462.9 us to 435.2 us of minimum
(about -6%, three pairs, every after-run lower), the 2,402-line file
from 297.0 to 265.5 us (about -11%), and the plain file from 174.3 to
154.2 us (about -12%). Request timings were unchanged, as expected:
they exclude the edit notification. An allocation-failure test runs the
tokenizer and `Ast.parseTokens` through every failure index; it caught a
double free where a later `errdefer` freed the token slice a second time
after the tree already owned it. The full suite is green.

## Current baselines

CPU-time timer, post-edit (`fresh`), 501 rounds, minima in microseconds,
recorded after the binding-map, unpoisoned-deinit, walker, node-range,
root-child-cursor, binding-pointer, and text-call-cache changes at load 16. Use these as the comparison points for the next
round of work.

| workload | min |
| --- | --- |
| global completion, 200 identical instantiations | 641.5 us |
| global completion, doc-comment-heavy file (2,521 declarations) | 359.4 us |
| global completion, plain file | 201.5 us |
| semantic tokens, doc-comment-heavy file | 748.3 us |
| semantic tokens, plain file | 460.9 us |
| inlay hints, full 2,402-line range | 503.5 us |
| folding ranges, full 2,402-line range | 181.1 us |
| document symbols, doc-comment-heavy file | 406.3 us |
| didChange, doc-comment-heavy file (trivia-only edits) | 5.5 us |
| didChange, plain file | 117.6 us |
| didChange, 2,402-line file | 193.2 us |
| hover, doc-comment-heavy file | 8.2 us |

Re-recorded after the binding-map, deinit, walker, node-range, cursor,
and binding-pointer changes; earlier tables in this section are
superseded.

Repeat requests without an edit are served from result caches: 0.2-1 us
for completion (when the position has no items), semantic tokens, range
semantic tokens, document symbols, folding ranges, hover, definition,
document highlight, and references; 0.3-0.8 us for viewport inlay hints
and range tokens.

## Response serialization is now measured

The request benchmarks stop at the typed result; the real server then
serializes it. The tool gained `completionSerialized` and
`semanticTokensSerialized`, which run the same response writers the
server uses. On the doc-comment fixture serialization adds 154 us to a
completion request and 370 us to a semantic token request (36%), so it
is a first-class cost, not noise.

## Semantic token numbers are written directly

Every compact semantic token value went through `unsignedNumber`, which
built the digits in a stack buffer and then appended them with two
runtime-length `append` calls (two `memcpy` calls) for at most ten
digits. A token-specific writer now stores digits straight into the
output buffer with a single bounds check per value.

`semanticTokensSerialized` after an edit, CPU-time timer, 501 rounds,
interleaved pairs: the doc-comment fixture moved from 1419.0 us to
1291.4 us of minimum (about -9%, serialization alone about -32%), and
the plain fixture from 641.0 us to 594.7 us (about -7%). The serializer
test now covers 0, 9, 10, 99, 100, and the u32 maximum against the
generic JSON path. The full suite is green.

## Document symbols and inlay hints get direct serializers

Neither response had a specialized writer, so both went through
reflection serialization. Serializing 2,521 document symbols cost about
575 us on top of a 420 us request, and 1,601 inlay hints cost about
284 us on top of a 700 us request.

Both now write the envelope, positions, ranges, and nested children into
one buffer and return null (falling back to the generic serializer) when
a result uses a field they do not emit. Tests compare their output byte
for byte with the generic path, including nested children, empty child
lists, details, markup tooltips, and padding flags.

`documentSymbolSerialized`: 1004.9 us to 698.1 us of minimum (about
-30%, three interleaved pairs, every after-run lower).
`inlayHintSerialized` over the full 2,402-line range: 1040.6 us to
897.0 us (about -14%). Analysis-only timings were unchanged on both
fixtures. The full suite is green.

## Folding ranges get a direct serializer

Reflection serialization added 61 us to a 202 us folding request on the
2,402-line fixture. The dedicated writer emits the fields in declaration
order, reuses the fast integer path for line and character numbers, and
falls back to the generic serializer for custom range kinds.
Byte-identical output is covered by a test.

`foldingRangeSerialized`: 256.9 us to 231.2 us of minimum (about -10%,
three interleaved pairs, every after-run lower).

## Vectorized JSON string scanning did not pay off

`JsonBuffer.string` scans every byte for characters that need escaping.
Skipping plain runs sixteen bytes at a time with `@Vector(16, u8)` was
measured on the serialized completion response, whose labels and details
are short enough that the vector setup rarely amortizes. Three
interleaved pairs: 816.5 us before and 819.7 us after on the minima,
mixed order. Reverted.

## Larger completion capacity hints did not pay off

`completionCapacityHint` ignored documentation text, so the serializer
grew the buffer while writing. Adding the documentation length made the
initial allocation about twice the final size on the doc-comment
fixture, and the closing `realloc` to the exact size then copies and
poisons the discarded tail. Three interleaved pairs: 885.7 us before and
909.8 us after on the minima, every after-run higher. Reverted.

## Skipping the exact-size response shrink did not pay off

`finishResponse` reallocates the JSON buffer down to the written length.
Skipping that shrink (leaving the capacity hint's slack in place) was
measured on the serialized completion and semantic token responses:
completion minima averaged 942.2 us before and 943.4 us after, semantic
tokens 1791.6 us and 1760.7 us with mixed order. The allocator resizes
large buffers in place, so the shrink is not a cost worth changing the
ownership contract for. Reverted.

## Preheating the request arena did not pay off

Analysis requests start from an empty message arena and grow
geometrically; a 134 KiB document allocates a few megabytes per request.
Preheating the arena with one chunk of `max(64 KiB, source length)`
before creating the analyser was measured through an environment-gated
branch in `initAnalyser` so both sides shared one binary: three
interleaved pairs on post-edit semantic tokens moved from 1307.8 us to
1340.8 us of minimum, every preheated run higher. Reverted.

## JSON byte and token-number writers are inlined

Sampling the serialized semantic token response showed
`JsonBuffer.tokenNumber` and `JsonBuffer.byte` as the largest
response-writer frames: about 63 us and 29 us per request across five
thousand values. Both helpers are tiny, so forcing them inline lets the
loop fold the bounds check and digit writes.

Serialized requests, interleaved pairs: semantic tokens 1603.4 us to
1504.0 us of minimum (about -6%, three pairs, every after-run lower),
completion 901.1 us to 871.3 us (about -3%), document symbols about
-2.6%, and folding ranges about -1.5%. Serializer tests still compare
byte-identical output with the generic path. The full suite is green.

## Response buffers skip the poison pass

Every direct serializer allocated its output buffer through
`Allocator.alloc`, which fills the whole capacity with the safe-mode
poison pattern before the writer overwrites it, and released it through
`Allocator.free`, which fills it again. For a 55 KiB semantic token
payload that is about 190 KiB of pointless memset per request. JsonBuffer
now allocates and frees raw; the tail past the written length is never
read, and the returned slice remains a normal allocation the caller can
free.

Serialized requests, interleaved pairs: semantic tokens 1431.2 us to
1222.8 us of minimum (about -15%, three pairs, every after-run lower),
completion 822.3 us to 762.1 us (about -7%), document symbols about
-4.8%. The byte-identical serializer tests still pass.

## Edited source text skips the poison pass

Applying content changes copied the whole document through
`dupeSentinel` (whole-document changes) or `allocSentinel` (single
partial changes), which fills the new buffer with the safe-mode poison
pattern before the copies overwrite it. Both paths now raw-allocate the
sentinel-terminated buffer; every byte is written and the handle already
releases the source with `rawFree`.

`didChange` timing, CPU-time timer, 501 rounds, interleaved pairs: the
134 KiB doc-comment fixture moved from 462.8 us to 428.3 us of minimum
(about -7.5%, three pairs, every after-run lower), the plain file from
161.8 us to 155.1 us (about -4%), and the 2,402-line file about -2.4%.
The full suite is green.

## The harness measures without the document analysis arena

Production builds give documents of 64 KiB or more one arena for the AST
and derived indexes (`document_arena_backing_allocator` in `main.zig`),
while the benchmark server leaves it unset. Enabling it in the harness
(page allocator backing) on the 134 KiB fixture: `didChange` drops from
386.4 us to 328.3 us (about -15%) because the retired tree is released
in bulk, but `semanticTokens/full` rises from 1085.6 us to 1125.1 us
and completion from 630.5 us to 665.5 us (about +4-5%) because the
per-version scope build then allocates fresh page-backed chunks instead
of reusing the store allocator's slabs. End to end the two
configurations are close; the harness keeps the arena disabled so
historical comparisons stay valid, and the arena trade-off is recorded
here.

## The analysis arena is reused across document versions

Every edit created a new analysis arena and released the old one, so
each version re-faulted fresh page-backed chunks for the AST and the
scope. The handle now keeps the previous version's arena as a spare; the
next edit resets it (`retain_with_limit` at 16 MiB) and parses into it,
and the two arenas alternate. The retired tree's handle gets a borrowed,
non-owning view so its deinit neither frees the arena nor deinitializes
the structures inside it. Small documents still release the spare.

Measured with the arena enabled (production configuration for the
134 KiB fixture), CPU-time timer, 501 rounds, interleaved pairs:
`didChange` 327.9 us -> 308.5 us of minimum (about -6%, three pairs,
every after-run lower), `semanticTokens/full` 1046.5 us -> 1030.7 us
(about -1.5%), and completion 636.1 us -> 619.1 us (about -3%). The
harness keeps its arena-disabled default, so these numbers require the
temporary `document_arena_backing_allocator` harness. A test refreshes
four times under every allocation-failure index and checks the
alternation and tree contents.

## Cumulative comparison against the session-start binary

Wall clock, post-edit (`fresh`), 501 rounds, minima of two interleaved
runs, current build versus the binary from the start of the optimization
pass:

Re-recorded at a load average of 13.7 (the earlier table was taken
near 20); wall clock, 501 rounds, minima of two interleaved runs.

| workload | session start | now | change |
| --- | --- | --- | --- |
| global completion, 200 identical instantiations | 2579.0 us | 1158.4 us | about -55% |
| global completion, doc-comment file | 990.5 us | 577.1 us | about -42% |
| semantic tokens, doc-comment file | 1909.1 us | 964.7 us | about -50% |
| inlay hints, full 2,402-line range | 1270.3 us | 682.3 us | about -46% |
| document symbols, doc-comment file | 523.0 us | 413.9 us | about -21% |
| folding ranges, full range | 192.7 us | 183.7 us | about -5% |
| hover, doc-comment file | 14.8 us | 8.7 us | about -41% |

`didChange` cannot be compared directly because the session-start binary
predates the `didChange` benchmark mode; recorded minima went from about
503 us to 362 us over the campaign.

## Per-message arenas are free

The real server builds a fresh arena per message, while the benchmark
resets one arena per round. A `ZLS_FRESH_ARENA` mode now mirrors the
server so the difference is measurable: post-edit `semanticTokens/full`
on the doc-comment file stayed identical (1016.4 us retained versus
1018.4 us fresh on the minima of three interleaved runs). Pooling
message arenas would not pay, so the loop keeps creating them.

## The token array is written without per-value checks

The compact semantic token payload reserves 11 bytes per value, so the
data loop can never grow the buffer. A dedicated pass now writes commas
and digits directly, converting two digits per division with a 200-byte
pair table; the checked writer remains as the fallback when a result
does not fit the capacity.

`semanticTokensSerialized` after an edit, CPU-time timer, 501 rounds,
three interleaved pairs: 1105.5 us to 1091.3 us of minimum (about
-1.3%, every after-run lower). Serializer tests still compare
byte-identical output with the generic path.

## A shared binding cache is blocked by flag fragmentation

A new `completionAfterTokens` mode issues semantic tokens and then
completion in one round, both after the edit. On the doc-comment fixture
the pair costs 1431.1 us of minimum while the two requests cost 1024.2
and 612.4 us alone, so the second request already runs about 33% faster
(the scope build and the intern pool are warm).

The remaining second-request cost is per-request node resolution. A
persistent binding cache keyed by document version would share it, but
the heavy request types resolve with different analyser flags: semantic
tokens disables call-site references and doc comments, inlay hints
enables number-literal values, completion uses the defaults. Caching
only intern-pool bindings does not remove the ambiguity because
call-site inference can change what a node resolves to. The cache would
only be sound between requests with identical flags, which the heavy
requests never are, so it is not implemented.

## Exact-size line starts did not measure

`lineStarts` grew a list and copied it through `toOwnedSlice`. Counting
newlines first with a vectorized popcount pass and then allocating the
exact array was measured on post-edit `semanticTokens/full`: four
interleaved pairs gave 1060.5 us before and 1051.5 us after on the
minima, with two pairs favoring each side. Below the noise floor,
reverted.

## Arena-backed scopes skip the compaction

`DocumentScope.create` always compacted the pre-sized lists with
`shrinkToFit`, which moves the used elements twice: once in the
in-place compaction and once through the allocating fallback that the
arena cannot shrink in place. Now that the arena retains its chunks
across edits, both copies also stay alive. The compaction is skipped
when the handle owns an analysis arena.

Measured with the arena enabled (production configuration for the
134 KiB fixture), CPU-time timer, 501 rounds, four interleaved pairs:
post-edit `semanticTokens/full` moved from 1050.6 us to 1031.6 us of
minimum (about -3%, every after-run lower) and completion from 633.6 us
to 624.1 us (about -1.5%). Small documents keep compacting. The full
suite is green, including under ReleaseSafe.

## End-to-end verification of the campaign

After the raw-allocation, unchecked-writer, direct-serializer, and
spare-arena changes, the shipping configuration was verified end to end:
`zig build -Doptimize=ReleaseSafe` produces `zig-out/bin/zls`, and a
clean LSP session against the agent-learn workspace (initialize,
didOpen, completion, `semanticTokens/full`, shutdown, exit) returns a
91-item completion list, 1190 semantic token words, and exits with code
0. The full test suite passes in Debug and ReleaseSafe. Note that zls
sends a `window/logMessage` notification before the initialize response,
so probes must skip notifications when waiting for replies.

## Comment scanning starts at the last emitted token's end

`Builder.add` scanned for comments from the previous token's start, so
every token's text was scanned once more even though tokens never
contain comments. Starting at the last emitted token's end keeps the
scan covering only trivia.

Post-edit `semanticTokens/full`: the doc-comment fixture moved from
1038.0 us to 1023.4 us of minimum across three interleaved pairs (about
-1.4%, every after-run lower); the plain file improved about 4% on the
medians. The full suite is green.

## Identifier locations are reused when emitting

`writeIdentifier` and `writeFieldAccess` resolve the identifier's name
location, and for a plain identifier that location equals the token's
location. The builder now accepts that location for the next emission of
the same token instead of scanning the name a second time; escaped and
builtin identifiers keep the scan.

Post-edit `semanticTokens/full`, CPU-time timer, 501 rounds, three
interleaved pairs: the doc-comment fixture moved from 1034.0 us to
1003.2 us of minimum (about -3%, every after-run lower), and the plain
fixture improved about 8% on the medians. The full suite is green.

## Scope accessors take a pointer

`getScopeTag`, `getScopeChildScopesConst`, `getDeclarationLookup`, and
the other read-only accessors took the whole `DocumentScope` by value,
copying five `MultiArrayList` values and their slices per call. Scope
lookups call them thousands of times per request, so they now take a
`*const DocumentScope`; every call site already had an lvalue and needed
no changes.

Post-edit `semanticTokens/full` on the doc-comment fixture: about -2.7%
across six interleaved pairs (five favoring the change; host load made
the absolute minima swing between 990 and 1370 us), the plain fixture
about -1.6%, inlay hints unchanged. The full suite is green.

## One scope field slice per iterator step

`EnclosingScopeIterator.next` asked the document scope for the child
list and then for the locations, and each accessor recomputed the
`MultiArrayList` field pointers. One slice now serves both.

Post-edit `semanticTokens/full` on the doc-comment fixture: 972.6 us to
965.5 us of minimum across four interleaved pairs (every after-run
lower); the plain fixture was within noise. The full suite is green.

## Caching the scope field slice did not pay off

Every scope accessor recomputed the `MultiArrayList` field pointers with
`slice()`. Caching the slice on the document scope after the build
looked cheaper, but the cached view then loads five pointers plus
length and capacity from memory per access while `slice()` recomputes
them from comptime-known offsets. Four interleaved pairs on post-edit
`semanticTokens/full`: 1144.5 us before and 1213.6 us after on the
minima (medians +1.9%), so the cache was reverted.

## Conditional binding save/restore did not measure

`resolveBindingOfNodeInternal` saved and restored the analyser's generic
and display binding pointers on every call, including cache hits, while
only the container-overlay branch mutates them. Making the save/restore
conditional was measured on post-edit `semanticTokens/full`: four
interleaved pairs gave 1008.6 us before and 1006.1 us after on the
minima with two pairs favoring each side (medians +0.3%). The compiler
already handles the unconditional version, so the variant was reverted.

## Full mode skips the partial-token filter

`addDirect` ran a twenty-case switch whose only effect is dropping
keyword, comment, and string classes in partial mode. The check now
lives inside the partial branch, so full mode (the common client
configuration) skips the switch for every emitted token.

Post-edit `semanticTokens/full` on the doc-comment fixture: 1143.0 us to
1095.9 us of minimum across four interleaved pairs (about -4%, every
after-run lower); the plain fixture and range requests were within
noise. The full suite is green.

## Skipping the comment scan for adjacent tokens did not measure

Guarding the per-token comment scan with `loc.start > source_index`
looked free for adjacent tokens, but the original call was inlined with
an early return and the new branch varies per token. Four interleaved
pairs on post-edit `semanticTokens/full`: 992.8 us before and 1016.1 us
after on the minima (medians +2.6%), so the guard was reverted.

## Single-line doc comments skip the copy

`collectDocComments` always allocated and copied the joined text, even
when a declaration carried exactly one doc comment line, which is the
common case. The single-line path now returns a slice of the source
applying the same leading-space stripping rule.

Post-edit completion on the doc-comment fixture: 615.4 us to 588.9 us of
minimum across four interleaved pairs (about -4%, every after-run
lower); hover was unchanged. The full suite is green.

## Caching multi-line doc comment slices did not measure

The fill pass rescanned each doc comment line after the sizing pass.
Caching the first eight line slices and deriving the remaining token
indexes was measured on post-edit completion: four interleaved pairs
gave 581.9 us before and 585.9 us after on the minima (medians -1.9%),
two pairs favoring each side. Below the noise floor, reverted; the
single-line fast path already captures the common case.

## Hoisting the scope slice out of the lookup walk did not measure

`lookupSymbolGlobalFromScope` recomputed the `MultiArrayList` field
pointers for the tag and parent reads on every scope step. Hoisting one
slice before the loop was measured across eight interleaved pairs:
1038.8 us before and 1062.4 us after on the minima, six pairs favoring
the original. Loading the slice's pointer array costs more than
recomputing it from comptime-known offsets, the same result as the
earlier scope-view cache attempt. Reverted.

## Reusing the validation child for the scope descent did not measure

When the scope memo's range contained the position but a child scope did
too, the descent restarted from the root even though the validation had
already found the containing child. Descending from that child is
algorithmically shorter but was within noise across six interleaved
pairs: 972.0 us before and 969.2 us after on the minima, four pairs
favoring the change and two not. Reverted to keep the lookup path
simple.

## Symbol names skip re-tokenization

`tokenNameMaybeQuotes` called `tree.tokenSlice` for every document
symbol, and `tokenSlice` re-runs the tokenizer for tokens without a
fixed lexeme, so every identifier name re-tokenized itself. Plain
identifiers now scan their symbol characters; escaped and
string-literal names keep the tokenSlice path.

Post-edit `documentSymbol` on the doc-comment fixture: 419.2 us to
413.8 us of minimum across four interleaved pairs (about -1.3%, every
after-run lower). The full suite is green.

## Inlay label and builtin-name micro-optimizations did not measure

Two inlay paths looked promising but stayed inside the noise:

- Reading a builtin call's name through `offsets.tokenToSlice` (symbol
  scan) instead of `tree.tokenSlice` (which re-tokenizes tokens without
  a fixed lexeme) on an 800-builtin fixture: 176.6 us before and
  175.8 us after on four interleaved pairs, mixed order.
- Bump-allocating hint labels and tooltips in 1 KiB chunks instead of
  one arena allocation per string: the full 2,402-line range gave
  697.8 us before and 703.7 us after (medians +0.9%), and the builtin
  fixture +1.3%. Arena bump allocations are already cheap.

Both reverted.

## Completion label-index maintenance is cheap

The completion builder inserts every item's label into an open string
map so shadowed declarations merge. Skipping those inserts was measured
with a runtime flag in one binary (results discarded, so the missing
dedup did not matter): post-edit completion on the doc-comment fixture
gave 580.9 us with the index and 574.6 us without on the minima, about
1%. Maintaining the index costs ~6 us for 2,521 items, so changing the
dedup design is not worth it. The experiment was reverted.

## Sort-text generation costs about 1%

The completion finalization loop computes a sort score and writes a
`score_label` sort text per item. Skipping it entirely with a runtime
flag in one binary gave 595.6 us before and 585.5 us after on the
minima for the doc-comment fixture (about 1-2%, one pair tied). At
about 4 ns per item the generation is already negligible, and the sort
text is required for client ordering, so the experiment was reverted.

The scope build's self time is also flat now: the largest leaf in its
subtree is 12 samples of one millisecond in an eight-second sample
(tokenizer, map insert, `fullPtrType`, name scans, `fullFnProto`), so
no single build step stands out anymore.

## Dropping the mapping sort check did not measure

`writePositions` verifies that the emitted source mappings are sorted
before its linear pass, and the document symbol builder emits them in
source order by construction. Removing the check gave 413.9 us before
and 412.4 us after on four interleaved pairs (about 0.4%, every
after-run lower but well under a microsecond per thousand mappings).
The defensive check costs almost nothing and was kept.

## Workspace symbols are not measurable in this harness

A `workspaceSymbol` mode returns in 0.1 us because the benchmark server
initializes without workspace folders, so the handler finds nothing to
search and the lazy trigram store never builds. Measuring workspace
symbols would need a real on-disk workspace, which the in-process
harness does not provide; the mode was reverted.

## Exact-size line starts stay neutral at low load

The earlier two-pass `lineStarts` measurement was taken near load 20 and
was inconclusive. Re-tested at load 13.7 with four interleaved pairs:
978.5 us before and 980.8 us after on the minima (two pairs favoring
each side), confirming that the extra counting pass cancels the saved
list growth. Reverted again.

## Writing the token words directly was slower

`addDirect` staged the five payload words in a temporary array and
appended them with `appendSlice`. Writing the words into the reserved
buffer one by one looked cheaper but was consistently slower in both
orders (forward +3.5%, reverse +2.4% across eight interleaved pairs);
the staged copy compiles to a single vector store while the individual
stores do not. Reverted.

## ReleaseFast exposed an uninitialized cache read

Running the test suite with `-Doptimize=ReleaseFast` (not covered by CI)
crashed the analysis checks on meta.zig and generics.zig nine runs out
of ten. Bisecting found the commit that shares type-function evaluation:
`resolveFunctionTypeFromCallPrefix` copied the `generic_call_types`
value immediately after `getOrPut`, before checking whether the entry
existed. A freshly inserted slot holds uninitialized memory until the
substituted type is written, so the optional `evaluated` tag could read
as non-null in ReleaseFast and the reuse path returned a garbage
function type. Debug and ReleaseSafe happen to see a null tag, which is
why the suites never caught it.

The copy now only happens for existing entries. ReleaseFast analysis
checks pass eight of eight runs. The one remaining ReleaseFast failure
was the comptime union layout test: its expectations call `@sizeOf`
inside the test binary (compiled ReleaseFast), while the analysed
fixture saw zls's default `builtin.mode` (Debug), so safety tags
differed. `testCases` now installs a builtin module whose `mode`
matches `@import("builtin").mode` through the new
`testCompletionWithBuiltinMode` helper. With that, all three optimize
modes pass the full suite: Debug and ReleaseSafe as before, and
ReleaseFast 1379 of 1379 for the first time.

## Generic call binding maps grow without the poison fill

`sample` on the 200-instantiation completion fixture attributed about
15% of the round to the allocator's uninitialized fill. The collapsed
call tree placed the largest leaves under `TokenToTypeMap.put` and its
`ensureTotalCapacity`, reached from `resolveFunctionTypeFromCallPrefix`:
every generic call cloned the container's bound-parameter maps and then
grew them one insertion at a time, and each growth poisoned both the
key and the 152-byte `Type` value arrays before writing them. The
`value_params` clone doubled that again.

`multi_array_list` now has `ensureMapCapacityUnpoisoned` and
`cloneMapUnpoisoned`. The first grows the map's `MultiArrayList`
entries through the existing raw-allocation helper and only falls back
to the standard path when an index header must be allocated or grown;
the second copies entry arrays directly for maps still in the
linear-scan range. `resolveFunctionTypeFromCallPrefix` clones through
the new helper and sizes `meta_params`, `value_params`, and
`display_params` once for the parameters it can bind.

200-instantiation completion, CPU-time timer, 501 rounds, interleaved
pairs: minima 1141.5/1141.5/1147.0/1147.7 us before and
1108.2/1114.5/1102.5/1102.1 us after (about -3.4%, every after-run
lower). Re-measured after the bounds fix below at load 15-16:
1159.6/1164.5/1169.9/1183.0 us before and 1126.3/1127.9/1126.8/1117.8
us after (about -3.2%). Completion over aliased instances moved about
-0.6%; doc-comment completion, semantic tokens, and inlay hints stayed
within noise.

Debug and ReleaseSafe caught a bounds panic in the first clone
version: it resliced a zero-length `items()` slice to the source
length. Setting the destination length before the copy fixed it, and
the new unit test covers both the linear-scan clone and a map that has
crossed into the index-header path. All three optimize modes pass
1380 of 1380 tests.

## Retired trees and scopes skip the poison pass on free

Retiring a document version freed the old tree and scope through
`Allocator.free`, which fills every buffer with the safe-mode poison
pattern before handing it back. The benchmark harness does not enable
the analysis arena, and production only enables it for documents of
64 KiB or more, so small and medium documents paid this fill on every
edit. `multi_array_list` now has `deinitUnpoisoned`,
`deinitSliceUnpoisoned`, and `deinitArrayListUnpoisoned`, and
`DocumentScope.deinit` plus `Handle.deinit` use them for the scope
lists, the tree's token/node lists, and its extra/error arrays. The
lookup map still takes the standard path because its index header is
private.

`didChange`, CPU-time timer, 501 rounds, interleaved pairs:

- 200-instantiation file: minima 197.1/196.2/197.7/197.0 us before
  and 158.2/159.6/158.8/160.0 us after (about -19.5%, every after-run
  lower).
- Doc-comment-heavy file: minima 358.7/363.9/359.4 us before and
  300.6/301.0/303.8 us after (about -16%).

Completion and semantic token requests stayed within noise on both
fixtures (their rounds include the same edit, but the freed buffers are
reused by the following analysis). The full suite passes 1381 of 1381
in all three optimize modes.

## Inlay walks start from an unpoisoned stack

The inlay builder creates one `ast.Walker` per top-level node, and
every walker started with a single `append` and freed its stack after
the walk. On the 2,402-line fixture that is roughly 800 small stacks
per request, each poisoned on allocation and again on free. Walkers
now reserve eight entries through the new
`ensureArrayListCapacityUnpoisoned` helper, grow through it, and
release the stack without the poison pass.

Inlay hints over the full range, CPU-time timer, 501 rounds,
interleaved pairs: minima 739.2/741.7/742.3/743.3 us before and
693.4/695.5/693.3/701.1 us after (about -6%, every after-run lower).
Semantic tokens and completion stayed within noise, and all three
optimize modes pass 1382 of 1382 tests.

## Node range collection skips the poison fill

`ast.nodesAtLoc` collects a node range in two `std.ArrayList`s and
returns a copy. Only the node list was pre-sized, so the location list
grew (and both lists were poisoned on growth and on free), and the
returned copy was poisoned by `allocator.dupe` as well. Both lists now
grow through `ensureArrayListCapacityUnpoisoned`, are released through
`deinitArrayListUnpoisoned`, and the result is copied with the new
`dupeUnpoisoned` helper.

Inlay hints over the full range, CPU-time timer, 501 rounds,
interleaved pairs: minima 698.5/699.8/696.6/699.3 us before and
669.5/676.9/678.2/668.5 us after (about -3.5%, every after-run lower;
medians were mixed under the noisy host). All three optimize modes
pass 1382 of 1382 tests.

## Cumulative comparison after the binding-map and deinit changes

Wall clock, post-edit (`fresh`), 501 rounds, minima of two interleaved
runs at load 16, current build versus the binary from the start of the
optimization pass:

| workload | session start | now | change |
| --- | --- | --- | --- |
| global completion, 200 identical instantiations | 2537.8 us | 641.5 us | about -75% |
| global completion, doc-comment file | 991.9 us | 359.4 us | about -64% |
| semantic tokens, doc-comment file | 1915.3 us | 748.3 us | about -61% |
| inlay hints, full 2,402-line range | 1334.8 us | 503.5 us | about -62% |
| document symbols, doc-comment file | 519.4 us | 406.3 us | about -22% |
| folding ranges, full range | 193.5 us | 181.1 us | about -6% |
| hover, doc-comment file | 14.2 us | 8.2 us | about -42% |

`didChange` cannot be compared directly because the session-start binary
predates the benchmark mode. The later unpoisoned-deinit change alone
moved it from about 197 us to 158 us on the 200-instantiation file and
from about 363 us to 301 us on the doc-comment file; the current
baselines table records the resulting minima.

## Global symbol lookups advance a root-child cursor

`lookupSymbolGlobal` binary-searched the root's child scopes for every
identifier, and a large file has one top-level scope per declaration
(2,521 in the doc-comment fixture). The analyser now remembers the last
top-level scope and its position; lookups that move forward reuse it,
scan at most four following siblings, and descend from the matched
scope. Backward jumps and far gaps still take the binary search, so
jumping between the main document and imported modules keeps the old
cost.

Doc-comment completion, CPU-time timer, 501 rounds, interleaved pairs:
minima 580.5/584.5/579.8 us before and 559.5/556.6/559.0 us after
(about -3.6%, every after-run lower). Semantic tokens moved from
970.0/973.7 us to 949.4/947.6 us (about -2.5%), and inlay hints from
670.3/672.3 us to 647.0/641.8 us (about -3.7%). The 200-instantiation
completion stayed neutral, and the full suite passes 1382 of 1382 in
all three optimize modes.

## Global completion reserves snippet slots up front

`completeGlobal` reserved one item slot per declaration, then
`populateSnippedCompletions` added the static snippet items and grew
the list, copying every declaration item into a 50%-larger buffer.
The initial reservation now includes the static snippet list, so the
list never reallocates after the declaration loop and the final
capacity is smaller than the growth result.

Doc-comment completion, CPU-time timer, 501 rounds, interleaved pairs:
minima 558.1/559.9/558.9/555.9 us before and 555.0/550.4/554.1/552.6 us
after (about -1%, every after-run lower). Plain completion moved about
-1.3%, and the 200-instantiation completion stayed neutral. The full
suite is green.

## Binding resolution returns cached entries by pointer

`resolveTypeOfNodeInternal` asked `resolveBindingOfNodeInternal` for a
whole `Binding` (160 bytes: a 152-byte `Type` plus `is_const`) and then
kept only `.type`. The core now returns a pointer: cached entries point
into the node cache's fixed chunks, specialization entries point into
the map after a re-lookup, and uncached results (comptime interpreter,
computed bindings) are written to a caller-provided stack slot. The
value-returning wrapper stays for the other call sites.

Doc-comment completion, CPU-time timer, 501 rounds, interleaved pairs:
minima 552.5/549.8/546.2/550.1 us before and 541.8/546.6/545.9/543.0 us
after (about -1.2%, every after-run lower). The 200-instantiation
completion moved about -1.2%, semantic tokens about -1.7%, and inlay
hints about -1.1%. The full suite passes 1382 of 1382 in all three
optimize modes.

## Identical top-level calls share their resolved type by source text

Generated code repeats the same generic instantiation across
declarations. Each call was resolved independently even though the
callee, argument types, and container were identical. A per-request map
now keys the resolved type of a call by the call's source text, the
document, whether a container type was supplied, and the comptime
evaluation flags. It only applies to calls directly in the root scope
with no generic bindings or comptime interpreter, and it only stores
interned types and containers declared in another file, so inline
anonymous structs and same-file containers keep their own declaration
sites.

200-instantiation completion, CPU-time timer, 501 rounds, interleaved
pairs: minima 1084.1/1083.4/1085.7/1083.1 us before and
756.3/758.0/755.8/754.5 us after (about -30%, every after-run lower;
medians 1130-1155 us to 779-795 us). Doc-comment completion, plain
completion, and semantic tokens stayed within noise. A new completion
test resolves two identical imported type calls in one request. All
three optimize modes pass 1383 of 1383 tests.

## Negative results around allocation and lookup shortcuts

Four candidates measured worse and were reverted:

- Replacing the `shrinkAndFree` fallback's `setCapacity` with a raw
  exact-size allocation made `didChange` about 0.7% slower on the
  doc-comment file. The buffer is fully overwritten by the copy, so the
  compiler already drops the poison fill, and the custom path only
  changed the allocation shape.
- Giving `ast.Iterator` an array cursor instead of shifting its
  five-slot array made inlay hints about 1.5% slower: the larger union
  and extra byte loads outweighed the tiny `@memmove`.
- Routing the public `resolveTypeOfNode` through the pointer-returning
  binding path made semantic tokens 2-3% slower; the stack storage and
  pointer return prevented the value path's inlining.
- A fast path in `resolveBindingPtrOfNodeInternal` for calls without
  generic bindings or a container overlay made semantic tokens about 1%
  slower; the prologue branches were already cheap.

## Node ancestry descends by binary search instead of walking siblings

`ast.nodesOverlappingIndex` walked from the root and computed a
location for every preceding sibling until it found the branch
containing the cursor. On a large file the root has thousands of
declarations, so each call was linear in the number of declarations
before the cursor, and type resolution calls it repeatedly.

Valid trees now descend directly: root, container, and block children
come from sorted slices and binary-search by source range; other nodes
have few children and are scanned in order. Trees with parse errors
keep the sequential walker because error recovery can leave children
out of order. A unit test compares the two implementations for every
byte of a source containing containers, blocks, loops, and
expressions.

Measured on zls's own `src/analysis.zig` (about 1 MB), post-edit,
CPU-time timer:

- semantic tokens: minima 126.8/126.8/128.2 ms before and
  52.1/52.3/52.9 ms after (about -59%).
- completion inside a function body: minima 8029/8036/8366 us before
  and 7598/7393/7533 us after (about -8%).

The synthetic fixtures stayed within noise. All three optimize modes
pass 1384 of 1384 tests.

## Large-file profile after the ancestry descent

Sampling post-edit semantic tokens on `src/analysis.zig` (about 1 MB)
after the binary descent shows a flat profile: the largest leaf is the
allocator fill (about 1%), followed by binding resolution, the
tokenizer, scope iterator steps, declaration-map probes, and
`ast.lastToken`, each under 0.6%. No single request-side hotspot
remains.

Completion on the same file is dominated by the parse (tokenizer,
parser, and the AST node fill) and the scope walk (`ast.Iterator`
initialization and stepping). `didChange` itself takes about 4.8 ms;
the tokenizer and parser account for nearly all of it, while the
zls-side import collection and handle update stay under 0.2 ms. A raw
exact-size allocation for large `shrinkAndFree` results was measured
again here and stayed within noise (4784/4752/4775 us before,
4713/4727/4809 us after), confirming the fill is not the large-file
cost.

Further large-file gains need incremental parsing or scope rebuilds, or
parallel semantic-token generation, rather than more per-call
micro-optimizations.

## Trivia-only edits reuse the parsed tree and scope

An edit that stays inside one gap between tokens (whitespace or a
non-doc comment, anywhere in the file) leaves the AST, the token
stream, the imports, and the declaration structure unchanged. The
handle now detects that case before parsing: it finds the common
prefix and suffix with a vectorized scan, requires both ends of the
changed region to fall in the same trivia gap, and re-tokenizes the new
gap from the left token's end to verify that the same right token (or
EOF) still follows at its shifted position. When that holds it reuses
the token, node, and extra arrays, shifts every later token start by
the length delta, keeps the imports, and keeps the built document scope
after pointing it at the new source buffer and shifting every scope and
declaration-name location after the edit. Structural edits, error
trees, doc-comment edits, and edits that create tokens keep the parse
path. A test covers both the non-arena and arena configurations,
imports, scope lookups, append and removal, line-comment and whitespace
edits, code insertion and doc-comment fallbacks, and compares the
resulting token tags and starts with a fresh parse for every case.

Doc-comment fixture, post-edit, CPU-time timer, 501 rounds (the
benchmark alternates appending and removing a comment, so every round
now takes the trivia path):

- completion: minima 562.8/563.0/549.3 us before and
  354.2/354.3/357.9 us after (about -35%); medians 538-541 us to
  362-366 us.
- semantic tokens: medians 930-971 us to 760-790 us; minima about
  745 us.
- inlay hints: medians 638-650 us to 514-524 us; minima about 500 us.
- plain completion: minima 268.3/268.3 us to 201.5/202.0 us.
- didChange: medians 298 us to 5.7 us, minima 5.4 us.
- 200-instantiation completion: medians 763-778 us to 689-702 us;
  minima about 645 us.
- Large-file completion on `src/analysis.zig`: medians 7507-7541 us to
  5487-6052 us; minima about 5.1 ms.

A mid-file comment insertion on the 1 MB file measured 101-130 us of
`didChange` (the vectorized prefix/suffix scan plus shifting roughly
half the token starts), against about 4.8 ms for the full parse path,
so edits inside comments no longer pay the parser. A string-literal
edit on the same file measured 189-192 us (the suffix scan, the token
shift, and the import recollection), about -96% against the parse. On
the doc-comment fixture a string edit took about 18 us against about
310 us for the parse path. An identifier-reference edit on the 1 MB
file measured 342-344 us with the per-edit declaration scan and
163-166 us after the lazy name-token set (about -52%), against about
4.8 ms for the parse. A declaration rename on the same file measured
247-264 us: the tree and scope are reused and the lookup map is
re-hashed, about 90 us above a reference edit and about 18x faster than
parsing. A `const`/`var` keyword swap measured 178-205 us (medians
219-229 us), about 22-27x faster than parsing.

## Code edits reuse the unchanged token stream

When an edit still needs the parser, the tokenizer no longer starts
from the beginning. The handle finds the last unchanged non-EOF token
before the change, re-tokenizes from that boundary in the new source,
and resynchronizes at the first old token at or after the old change
end (verifying its tag and shifted start). The unchanged prefix and
suffix tokens are spliced around the new tokens and passed to
`Ast.parseTokens`. If the streams cannot be resynchronized the full
tokenizer runs. A test applies number, operator, insertion, removal,
and comment edits and compares the resulting token tags and starts,
node tags, and errors with a fresh parse for every case.

Code-edit `didChange` on the 1 MB file (`+` changed to `-`), CPU-time
timer, 101 rounds, interleaved pairs: minima 4835/4925/4893 us with the
full tokenizer and 2788/2804/2857 us with incremental tokenization
(about -42%). The arena reuse test no longer runs exhaustive allocation
failure injection because the standard `ArenaAllocator.reset` may
preheat its retained node with an allocation and swallow the failure;
refresh's OOM paths stay covered by the import-metadata test.

## Line indexes survive edits

`didChange` used to move the built line index to the retired handle and
reset it, so the first request after every edit rebuilt it from the
source. The index now lives across refreshes: `Handle.refresh` computes
the unchanged prefix and suffix once (also reused by the trivia and
incremental-token paths) and `patchLineStarts` rewrites the built array
in place. Starts at or before the change are kept, the starts inside
the changed region are recomputed from the new source, and later
starts are shifted by the length delta. The allocation is kept larger
than the slice (capacity with 1.5x growth), so edits that change the
line count reuse the spare capacity instead of reallocating; the common
in-place case only moves the suffix and fills the gap. A unit test
compares the patched array with `offsets.lineStarts` for appends,
removals, insertions at newline boundaries, empty sources, and a
repeated edit sequence that alternates between growing past the spare
capacity and shrinking back into it; an integration test checks the
index after trivia, token-content, and structural refreshes.

Doc-comment fixture, post-edit, CPU-time timer, 501 rounds, three
interleaved pairs: completion minima 359.2/358.4/357.5 us before and
351.3/352.0/350.4 us after (about -2%); medians 375-383 us to
361-376 us.

Large-file completion on `src/analysis.zig` (about 1 MB), post-edit,
CPU-time timer, 101 rounds, three interleaved pairs: minima
4867/4958/4859 us before and 4507/4472/4523 us after (about -7 to
-10%); medians 5471-5606 us to 5097-5316 us.

Timing the edit together with one completion in the same measurement
(the harness temporarily sent an untimed request after each timed
`didChange` so the index exists for the next edit) measured the full
edit-plus-request cycle: on the 1 MB file minima were
5215/5057/5580 us before and 4893/4641/5026 us after (about -6 to
-10%); on the doc-comment fixture minima were 384/403/386 us before and
371/370/383 us after. Without the capacity reuse, the same cycle was
neutral on the large file because the patch allocated and freed a full
array per edit.

## Node range collection descends by binary search

`ast.nodesAtLoc` computed a location for every child at every level
while descending to the requested range. On files with many top-level
declarations that made each inlay hint request pay for the whole
sibling list even when the client asked for a small viewport. Valid
trees now use the same reachable-child slices as the point-query
descent (`rootDecls`, container members, block statements) and
binary-search the enclosing run of children at each level; only the
returned run is copied. Nodes without a sorted child slice keep the
sequential scan, and malformed trees keep the original walker. A test
compares the fast path with the walker for every single-byte location
and for many ranges across a source containing containers, blocks,
loops, conditionals, switches, and calls.

Doc-comment fixture, inlay hints over lines 0-100, post-edit, CPU-time
timer, 501 rounds, three interleaved pairs: minima
62.5/62.9/62.5 us before and 33.8/33.6/33.8 us after (about -46%).
Compared against the line-index build alone (54.5/54.6/54.9 us), the
descent accounts for about -38%. Full-range inlay hints (lines
0-2100) went from minima 577.0/576.6 us to 555.5/551.7 us (about -4%),
and completion and semantic tokens stayed within noise.

`semanticTokensRange` also uses `nodesAtLoc`; on the same fixture
(lines 0-100, post-edit, 501 rounds, three interleaved pairs) minima
went from 92.1/91.7/91.9 us to 70.0/69.6/69.5 us (about -24%).

## Range requests no longer walk the whole file

A range that starts before the first declaration (for example at line 0
of a file with leading comments) made `ast.nodesAtLoc` return the root
node, so `semanticTokens/range` and `inlayHint` walked every top-level
declaration even for a one-line viewport. The root has no tokens of its
own, so it now returns the root declarations that intersect the range
instead; a single declaration that fully encloses the range is still
descended. Every other node keeps the enclosing-run rule because its
own tokens may lie outside its children. `semanticTokens/range` also
clamps emitted tokens and its comment scan to the requested range, so
the result no longer includes tokens outside the viewport. A new test
checks that every returned token stays inside the range, and the node
range test compares the fast path against a sequential reference.

Doc-comment fixture, `semanticTokensRange` over lines 0-100,
post-edit, CPU-time timer, 501 rounds, interleaved pairs: minima
69.5/71.0 us before and 44.0/44.0 us after (about -37%).

Large-file results on `src/analysis.zig` (about 1 MB), post-edit,
CPU-time timer, 21 rounds:
- `semanticTokensRange` over leading comments only (line 1, column 0):
  51.6 ms to 68.9 us.
- `semanticTokensRange` over lines 0-100: 53.1 ms to 173.7 us.
- `semanticTokensRange` over lines 0-1000: 50.4 ms to 3.48 ms.
- `inlayHint` over leading comments only: 104.8 ms to 66.7 us.
- `inlayHint` over lines 0-100: 106.1 ms to 364.9 us.

Full-document semantic tokens stayed within noise (minima 737-742 us
before and 741-744 us after across three interleaved pairs); the range
bounds are checked behind one `bounded` flag so the full path keeps its
previous emit loop.

Both range handlers now convert the requested range with the cached
line index (`rangeToLocIndexed`) instead of scanning the source prefix
from the start of the file. On `src/analysis.zig` the offsets benchmark
reports `range-to-loc` at 23.3/25.3 us per query for utf-8/utf-16
before and 12/16 ns with the index, so a viewport request deep in a
large file no longer pays a full-prefix scan. The end position is still
relative to the start, so only the viewport height is scanned. A test
compares the indexed conversion with `rangeToLoc` for every supported
encoding. The end-to-end benchmark always requests a range that starts
at line 0, so it cannot show this difference.

The same indexed conversion now backs `goto` (definition, type
definition, implementation, declaration), `selectionRange`, and the
code-action range start. Hover already used it. On `src/analysis.zig`
at line 20000, `definition` (which returns no symbol there, so the
measurement is the conversion) went from 33.3 us to 0.75 us, and
`selectionRange` from 104.3 us to 70.6 us; at line 1000 the savings
are 1.5-1.7 us. CPU-time timer, 21 rounds.

`selectionRange` also stopped walking the whole AST from the root for
each requested position. Valid trees now use the same binary descent as
`nodesOverlappingIndex` to collect the enclosing chain (root excluded,
matching the walker's open/close order); error trees keep the
sequential walker. The final index-to-position pass starts from the
first mapping with the cached line index instead of scanning the
document prefix.

On `src/analysis.zig`, post-edit, CPU-time timer, 21 rounds:
`selectionRange` at line 20000 went from 101.1 us to 10.2 us, at line
1000 from 11.1 us to 3.4 us, and at line 100 from 75.7 us to 42.0 us.
On the doc-comment fixture (line 100, 201 rounds) it went from 4.8 us
to 3.0 us.

## JSON strings escape in vector blocks

`JsonBuffer.string` switched on every byte to find the next character
that needs escaping. It now scans for the next control byte, quote, or
backslash a vector at a time and copies the clean runs, falling back to
the scalar scan for the tail. The rewrite also fixes a latent overflow:
an expanding escape (`\u0001` is six bytes) could leave the initial
reserve too small for the run after it, which the old code copied
without checking. A regression test uses a tight buffer and a
control character followed by a long run; another compares the output
for every byte value with a reference encoder.

Doc-comment fixture, serialized completion response, post-edit,
CPU-time timer, 501 rounds, three interleaved pairs: minima
446.3/441.9/444.2 us before and 411.2/413.3/413.5 us after (about -7%).
Semantic token serialization and the non-serialized request paths were
unchanged, as expected.

The references handler (also used by document highlight, rename, and
prepare rename) now converts the cursor with the cached line index as
well. On `src/analysis.zig` at line 20000, a reference request that
finds no symbol went from 33.4 us to 0.9 us; a real reference search at
line 1000 is dominated by the document walk and stayed unchanged.

## Negative result: field accesses in the source-text type cache

Extending the root-scope source-text type cache from calls to field
accesses (`std.mem.Allocator` and similar) measured neutral on 1 MB
completion: minima 4600.6/4552.2/4589.8 us before and
4615.3/4666.4/4577.6 us after across three interleaved pairs, so the
change was reverted.

## Document highlights survive cursor moves

`textDocument/documentHighlight` collected references by walking the
whole file on every cursor move; repeated requests at a real symbol
were not cached. The store now keeps the highlight ranges keyed by the
target declaration (file, name token, target count), the global
analysis generation, and the position encoding, so moving the cursor
between occurrences of the same symbol reuses the collected ranges.
The key is position-independent; any document change bumps the
generation, and the cache is capped and cleared when full. The source
hash is intentionally not part of the key: the generation already
changes on every document change, and including the hash would add a
full-source Wyhash to every first request after an edit. A test
requests highlights at two positions of one symbol and then after an
edit that removes one occurrence.

`documentHighlight`, CPU-time timer, repeated requests without edits:
on `src/analysis.zig` line 1000 minima went from 3194.8 us to 0.7 us;
on the doc-comment fixture line 100 minima went from 180.1 us to
1.0 us. The first request after an edit (cache miss) stayed within
noise: minima 3243/3275/3148 us before and 3212/3261/3175 us after
across three interleaved pairs.

## Cumulative request timings after the line-index and range work

Post-edit (`fresh`), CPU-time timer, minima of one run per method
(101 rounds on the doc-comment fixture, 21 rounds on the 1 MB file),
comparing the build before this optimization pass with the current
one:

| method (doc-comment fixture) | before | after |
| --- | --- | --- |
| completion | 363.0 us | 351.7 us |
| semantic tokens | 749.9 us | 739.3 us |
| inlay hints (0-100) | 63.0 us | 33.7 us |
| document symbols | 408.8 us | 399.3 us |
| folding ranges | 243.3 us | 242.5 us |
| document highlight | 170.5 us | 170.4 us |
| references | 169.8 us | 170.5 us |
| hover | 12.3 us | 2.4 us |
| definition | 2.3 us | 2.0 us |
| selection range | 4.8 us | 3.1 us |

| method (1 MB `analysis.zig`) | before | after |
| --- | --- | --- |
| completion | 5051.3 us | 5023.6 us |
| semantic tokens | 52903.7 us | 52052.0 us |
| inlay hints (0-100) | 106327.8 us | 4785.4 us |
| document symbols | 3278.7 us | 3111.0 us |
| folding ranges | 5194.0 us | 4947.2 us |
| document highlight | 3169.0 us | 3141.9 us |
| references | 3149.1 us | 3101.5 us |
| hover | 188.7 us | 10.5 us |
| definition | 12.1 us | 12.5 us |
| selection range | 11.3 us | 3.4 us |

The first-request-after-an-edit paths for document highlight and
references are unchanged (the caches are keyed by the analysis
generation); the large gains are viewport-bounded requests, indexed
position/range conversion, and line-index reuse across edits.

## Semantic tokens skip const value evaluation

Resolving a `const` with an explicit type coerces the initializer to
recover its exact value, which can run the comptime interpreter.
Semantic token classes depend only on the declared type, so the token
handlers now set `resolve_const_values = false` and the var-decl
resolution returns the declared instance type directly. Completion
keeps the default because its generic/comptime reduction tests rely on
the value (turning it off failed four completion tests).

Large-file semantic tokens on `src/analysis.zig`, post-edit, CPU-time
timer, 21 rounds, three interleaved pairs: minima 49829.7/50124.2/
49673.0 us before and 44154.1/43942.1/43773.9 us after (about -12%);
medians 51223-52744 us to 46223-47572 us. The range request over lines
0-1000 improved by about 3% (minima 3274.3/3206.9 us to
3219.5/3106.5 us), and the doc-comment fixture stayed within noise
because its declarations do not need value evaluation.

The inlay hint handler sets the same flag: a type hint shows the
declared type, and every evaluated const value has that same type.
Full-document inlay hints on `src/analysis.zig`, post-edit, CPU-time
timer, 21 rounds, three interleaved pairs: minima
101705.3/104753.3/105516.0 us before and 81377.8/83214.5/82696.7 us
after (about -21%); medians 105251-110684 us to 85468-86772 us. A
1000-line viewport and the doc-comment fixture stayed within noise
because they contain few consts with explicit types.

Disabling `collect_doc_comments` for inlay hints as well measured
neutral on full-document hints (minima 87196/81535/79961 us before and
81561/80964/79960 us after across three interleaved pairs, medians
mixed), so it was reverted. Completion keeps const value evaluation
enabled: disabling it failed four generic/comptime reduction tests.

## Cache keys no longer alias flags and generations

The ranged/full cache keys packed the analysis generation into the same
low 32 bits as the encoding, partial/overlapping, and hover-kind flags
(for example `encoding << 8 | hover_kind << 9 | generation` and
`encoding << 8 | limited << 16 | overlapping << 17 | generation`).
Generation bits could therefore set a flag bit, and utf-32 could alias
plaintext hover kind. A single client session uses one encoding and one
hover kind, so the collision was unreachable in practice, but the keys
now keep every flag in the low 32 bits and start the generation at bit
32. All five affected keys (full and range semantic tokens, document
symbols, inlay hints, folding ranges) use the same layout.

## Folding ranges inline the token-end conversion

`folding_range.Builder.add` asks for a token end for almost every range
and the shared `offsets.tokenToLoc` was not inlined at those call
sites. The feature now calls a local helper that forces the shared
conversion inline. Large-file folding ranges on `src/analysis.zig`
(line 1000, post-edit, CPU-time timer, 21 rounds, three interleaved
pairs): minima 5031.3/5078.4/4994.1 us before and 4877.1/4826.9/4864.3
us after (about -3%); medians 5099-5459 us to 4938-5149 us. On the
doc-comment fixture (501 rounds) minima went from 240.0 us to 234.3 us.

## Incremental edits convert their range with the line index

A single-range `didChange` converted the edit range by scanning the old
document prefix (`offsets.rangeToLoc`). The change handler now passes
the handle's line index through a new indexed entry point, so an edit
deep in a large file no longer pays that scan; the conversion cost
itself was measured in the offsets benchmark above (23-25 us per query
on `src/analysis.zig` before, 12-16 ns with the index). A whole-document
change supplies different bytes, so the index is only used when no
whole-document change precedes the partial change; a test covers both
cases.

## References reuse collected locations

`textDocument/references` walked the file (and workspace candidates for
public symbols) on every request. The store now caches the locations
keyed by the target declaration (file, name token, target count), the
global analysis generation, the encoding, and the include-declaration
flag; each cached URI is copied into store memory. Any document or
build-config change bumps the generation, and the cache is capped at
eight entries (and skips results with more than 4096 locations). A test
requests references at two positions of one symbol, with and without
the declaration, then after an edit.

`src/analysis.zig` (about 1 MB), CPU-time timer, 21 rounds, requests at
line 352 (`Analyser`): repeated requests without edits went from
3897.9 us to 5.6 us. The first request after an edit (cache miss)
stayed within noise (minima 3691.0/3370.9 us before and
3501.5/3716.9 us after across interleaved pairs).

## Negative result: walker leaf fast path

Letting `ast.Walker` return a leaf's open and close without pushing a
stack entry (via pending-open/pending-close fields, with `skip` and
`parentNode` adjusted) measured neutral to slightly worse on document
symbols: minima 3247.8/3234.5/3498.8 us before and
3474.3/3365.9/3301.3 us after across three interleaved pairs. Most
nodes have children, so the extra per-call branches offset the saved
pushes, and the change was reverted.

A separate `empty` iterator variant for leaf nodes (avoiding the 20-byte
array payload write in `Iterator.init`) measured within noise on
document symbols across six interleaved pairs (min-of-mins 3089.6 us
before and 3067.3 us after, medians mixed), so it was reverted as well.

Sizing the semantic token buffer from the requested range instead of
the document token count measured neutral to worse with a fresh
per-message arena (`ZLS_FRESH_ARENA=1`): 1 MB range minima
3333/3674/3515 us before and 3533/3853/3325 us after, medians
3919-4228 us to 4177-4546 us. The large first allocation doubles as
the request arena's bump region, so shrinking it adds backing
allocator calls. Reverted.

Pre-sizing the folding range list to `tree.nodes.len / 4` entries
before the walk made the 1 MB request about 20% slower (minima
4852/4885/4936 us before and 5816/5838/5935 us after across three
interleaved pairs), likely from the larger up-front allocation
displacing the AST and scope from caches. Reverted.

Growing the document symbol stack on demand instead of reserving one
entry per AST node was also slightly slower with a fresh per-message
arena: 1 MB minima 3031/3035/3111 us before and 3088/3128/3171 us
after; docs minima 402.2/402.9 us to 414.1/415.4 us. The arena
allocation is cheap enough that the per-open capacity check costs more.
Reverted.

## Semantic token classes survive trivia-only edits

Trivia-only edits reuse the token and node arrays, and the document
scope is shifted with the tokens, so every semantic token class is
unchanged. `Handle` now carries a `creation_id` (unique across handle
lifetimes) and a `structural_generation` that only changes when the
tree is replaced or token tags/text change (const/var swaps, identifier
or literal edits); `refreshTriviaOnly` reports which reuse happened.
The store caches one `types` byte and one `mods` u16 per token for the
last two documents, keyed by creation id and checked against the
structural generation, the token count, and the overlapping-token
flag. A full request records the classes while walking (only when the
walk emits tokens in source order; otherwise the recording is
discarded); the next request on the same structural version replays
`Builder.add` for each classified token, which re-encodes positions
and re-scans comments without walking the tree or resolving symbols.
The recording arrays are allocated with the store allocator and handed
to the cache without a copy. Partial mode and range requests neither
record nor replay, and closing a handle drops its entry. A test
compares the replayed payload with a fresh computation after a
comment edit, after inserting a blank line, and after renaming a
reference (which bumps the structural generation).

Doc-comment fixture, full semantic tokens, post-edit, CPU-time timer,
201 rounds, interleaved pairs: minima 747.1/746.2 us before and
137.0/136.4 us after (about -82%). `src/analysis.zig` (about 1 MB),
21 rounds, three interleaved pairs: minima 45754.2/43903.8/43747.7 us
before and 2716.8/2618.3/2675.0 us after (about -94%). Range requests
and repeated requests without edits (served by the encoded payload
cache) stayed unchanged. The agent-learn end-to-end probe still
reports the expected 1270/1265 token words after its comment edits.

Range requests record and replay a token-index span as well. The
recorded classes are stored offset by the span start, so a viewport
request only allocates and records the tokens it can emit; a later
request whose token span lies inside the recorded span replays it. The
span starts one token before the range so a token straddling the start
is included, and ends at the first token starting at or after the
range end. The test now also requests a range, edits a comment, and
requests a subrange, comparing every payload with a fresh computation.

`semanticTokensRange` over lines 0-1000 of `src/analysis.zig`,
post-edit, CPU-time timer, 21 rounds, three interleaved pairs: minima
3421.6/3497.5/3270.3 us before and 181.4/128.5/130.9 us after (about
-96%). On the doc-comment fixture (201 rounds) minima went from
44.1/44.2 us to 14.3/14.5 us.

## Inlay hints replay across trivia-only edits

Inlay hints depend only on the walked node run, the tree, and the
configuration, so a trivia-only edit keeps every hint. Each internal
hint now records the token that determines its position (token start,
token end, or the end of the previous token for multiline strings).
The store caches the hint list of one node run as token indices plus
packed label and tooltip strings, keyed by creation id and checked
against the structural generation, hover kind, encoding, a hash of the
seven hint configuration flags, and the node run signature (first,
last, and count). A matching request rebuilds the hints from the
tokens, recomputes positions with the line index, and converts them;
otherwise the walk records the cache entry after building the hints.
A test compares the replayed hints with a fresh computation after a
comment edit and after changing an argument (which bumps the
structural generation).

`src/analysis.zig` (about 1 MB), post-edit, CPU-time timer, 21 rounds,
three interleaved pairs, full-document range: minima
83195.2/82516.5/82499.3 us before and 500.0/509.3/499.9 us after
(about -99%). A 100-line viewport (51 rounds) went from minima
358.9/354.5 us to 67.3/67.8 us. On the doc-comment fixture (201
rounds) minima went from 33.4/34.0 us to 11.3/11.2 us.

## Document symbols replay across trivia-only edits

Document symbols depend only on the tree, so a trivia-only edit keeps
every symbol. The internal symbol now records the declaration's token
range, and the store caches the pre-order symbol list (name token,
token range, kind, child count, and a packed copy of the detail string)
per structural generation. A matching request rebuilds the symbol tree
from the tokens, recomputes locations with `nodeToLoc`, and reuses
`convertSymbols` for positions. Replayed symbols borrow the token
cache's detail strings, so the handler does not copy them into the
encoded result cache; repeated requests after a trivia edit replay
again instead of holding dangling slices. A test compares replayed
symbols with a fresh computation after a comment edit and after
renaming a function (which bumps the structural generation).

`src/analysis.zig` (about 1 MB), post-edit, CPU-time timer, 21 rounds,
three interleaved pairs: minima 3136.5/3175.3/3299.2 us before and
214.0/280.7/214.8 us after (about -93%). On the doc-comment fixture
(201 rounds) minima went from 398.9 us to 149.4 us.

## Document highlights replay occurrence tokens

Highlights of one symbol are the same occurrences after a trivia-only
edit; only their ranges move. The reference builder can now record the
occurrence tokens, and the store caches them per creation id, checked
against the structural generation, the target declaration (file hash,
name token, target count), and the encoding. A matching request
rebuilds each range from the token with the cached line index and
stores the result in the encoded highlight cache (ranges are plain
values). A test compares highlights with a fresh computation after a
comment edit and after renaming a reference (which bumps the
structural generation).

`src/analysis.zig` (about 1 MB), highlight at line 352 (`Analyser`),
post-edit, CPU-time timer, 21 rounds, three interleaved pairs: minima
3402.2/3344.3/3326.3 us before and 43.5/43.2/43.8 us after (about
-99%).

## Token-based folding ranges replay across trivia edits

Doc-comment, import, and node folding ranges depend only on tokens, so
trivia-only edits only move them. The builder now keeps token-based
ranges separate from line-comment groups and `//#region` markers, which
are recomputed from the source on every request (an edit can change
grouping or markers). The store caches the token-based ranges plus the
byte length of every token per structural generation; each trivia edit
appends its `(old_end, delta)` to a small shift log (up to eight edits,
then the entry is dropped), and a request applies the shifts while
copying the ranges instead of walking the tree. The token lengths also
remove the per-token lexeme scan from the line-comment pass. A test
compares folding ranges with a fresh computation after two comment
edits and after renaming a constant (which bumps the structural
generation).

`src/analysis.zig` (about 1 MB), post-edit, CPU-time timer, 21 rounds,
three interleaved pairs: minima 4950.8/4834.0/4795.8 us before and
2422.5/2383.8/2418.5 us after (about -50%). On the doc-comment fixture
(501 rounds) minima went from 224.3 us to 142.5 us.

## Semantic token replays skip the lexeme scan

The recorded token classes now also store each emitted token's byte
length, so replaying a token derives its location from `tokenStart`
plus that length instead of re-scanning the lexeme. The lengths are
recorded while the full walk already computes the token location, so
recording adds no tokenization work.

`src/analysis.zig` (about 1 MB), full semantic tokens after a trivia
edit, CPU-time timer, 21 rounds, three interleaved pairs: minima
2727.5/2771.8/2746.5 us before and 1671.6/1635.0/1653.5 us after
(about -40%). The range request over lines 0-1000 improved from minima
124.7/125.0 us to 104.7/109.3 us, and the doc-comment fixture from
138.0 us to 104.3 us.

The `//#region` scan in folding ranges used the linear three-byte
substring search; it now finds slashes with the vectorized scalar
search and checks the following bytes. Replayed folding ranges on
`src/analysis.zig` (about 1 MB, post-edit, CPU-time timer, 21 rounds,
three interleaved pairs) went from minima 2361.6/2255.0/2352.5 us to
1831.1/1837.8/1812.3 us (about -20%); the doc-comment fixture (501
rounds) went from 143.5 us to 84.6 us.

The semantic token builder no longer scans a gap for comments when it
is shorter than two bytes: a comment needs at least `//`. Replayed
full semantic tokens on `src/analysis.zig` (about 1 MB, post-edit,
CPU-time timer, 21 rounds, three interleaved pairs) went from minima
1613.8/1620.5/1594.9 us to 1521.9/1499.7/1533.3 us (about -5%); the
range request over lines 0-1000 from 105.1/106.3 us to 101.0/103.5 us,
and the doc-comment fixture from 103.4 us to 96.4 us.

The folding line-comment pass now skips trivia gaps shorter than two
bytes as well, since a line comment needs `//`. Replayed folding
ranges on `src/analysis.zig` (about 1 MB, post-edit, CPU-time timer,
21 rounds, three interleaved pairs) went from minima
1852.5/1853.5/1818.3 us to 1463.2/1475.4/1495.9 us (about -19%); the
doc-comment fixture (501 rounds) went from 82.9 us to 71.3 us.

The recorded token classes now also keep the ascending list of emitted
token indices, so a full replay visits only emitted tokens instead of
scanning every token slot, and a range replay binary-searches the list
for its span. Replayed full semantic tokens on `src/analysis.zig`
(about 1 MB, post-edit, CPU-time timer, 21 rounds, three interleaved
pairs) went from minima 1875.8/1879.5/1903.4 us to
1792.1/1858.1/1855.9 us (about -3%); the range request stayed within
noise across five pairs, and the doc-comment fixture went from 124.3 us
to 119.3 us.

## Completion skips callsite scans for function signatures

Global completion resolves the type of every visible declaration to
build item details, kinds, and snippets. For a function whose signature
contains `@TypeOf(<anytype parameter>)`, resolving that parameter type
ran `resolveCallsiteReferences`, which scans every call site of the
function across the workspace and resolves each argument just to refine
an anytype parameter. The signature formatter prints anytype parameters
as `anytype` regardless of that refinement, so completion now disables
`collect_callsite_references` while resolving a function declaration's
type. Non-function declarations and field-access completion keep the
callsite inference.

`src/analysis.zig` (about 1 MB), completion at line 352 after a trivia
edit, CPU-time timer, 21 rounds, three interleaved pairs: minima
5567.4/5843.4/5535.4 us before and 2732.5/2665.5/2716.7 us after
(about -51%). Completion responses at four positions in the same file
(including inside the affected function body) were byte-identical
before and after, and the completion tests stayed at 737/737.
