# Is buffa's DescriptorPool / DynamicMessage usable from a Rustler NIF?

Sources: `anthropics/buffa` @ `main` (v0.9.1, pushed 2026-07-24), read from a local clone;
`connectrpc/connect-rust` @ `main`; `rusterlium/rustler` @ `main` (v0.38.0). Every claim below
cites a file path in one of those repos, or a live URL. Verified by compiling and running a
prototype against the real crate (see **Prototype** at the end).

## Verdict

**The bet holds.** `DescriptorPool::decode(&[u8])` builds a fully linked, editions-feature-resolved
pool at runtime from serialized `FileDescriptorSet` bytes; `DescriptorPool`, `DynamicMessage`, and
`Value` are all `Send + Sync + 'static` (compile-verified), so the pool drops straight into a
`rustler::ResourceArc`; and `ReflectMessage::for_each_set` enumerates set fields with descriptor +
value in one pass, so the decode walk needs no descriptor-driven second pass. The cost is real but
bounded: the panic surface is small and every panicking entry point has a `try_` twin, Rustler
already wraps NIF bodies in `catch_unwind`, and the two genuine gaps are (a) `DynamicMessage::decode`
accepts no `DecodeOptions` so its 32 MiB element-memory budget is not tunable (buffa issue #359) and
(b) the JSON path is bounded by nothing at all (buffa issue #330).

## Key APIs

### Runtime pool construction — `buffa-descriptor/src/pool.rs`

```rust
// buffa-descriptor/src/pool.rs:214
#[derive(Clone, Debug, Default)]
pub struct DescriptorPool { /* all fields private: Vec<..> + BTreeMap<..> */ }

impl DescriptorPool {
    // :258  — from an already-decoded set
    pub fn new(set: FileDescriptorSet) -> Result<Self, PoolError>;

    // :284  — THE ONE WE WANT. Raw bytes, treated as untrusted.
    pub fn decode(bytes: &[u8]) -> Result<Self, PoolError>;

    // :313  — same, with caller-supplied decode limits
    pub fn decode_with_options(
        bytes: &[u8],
        opts: &buffa::DecodeOptions,
    ) -> Result<Self, PoolError>;

    // :333 — transactional: on error the pool is left unchanged. Deep-clones the
    // existing pool per call that introduces new files, so batch your files.
    pub fn add_file_descriptor_set(&mut self, set: FileDescriptorSet) -> Result<(), PoolError>;
}
```

There is **no compile-time registration requirement**. `pool.rs:1-24` describes construction as a
two-pass register/link over the `FileDescriptorProto`s, and `docs/guide.md:1851` states the input is
"the output of `protoc --descriptor_set_out`, `buf build -o set.binpb`, a schema registry, or a gRPC
server-reflection peer."

Lookups (all on `&self`, `buffa-descriptor/src/pool.rs`):

```rust
pub fn message_by_name(&self, full_name: &str) -> Option<&MessageDescriptor>;   // :533
pub fn message_index(&self, full_name: &str) -> Option<MessageIndex>;          // :581
pub fn message(&self, idx: MessageIndex) -> &MessageDescriptor;                // :565
pub fn enumeration(&self, idx: EnumIndex) -> &EnumDescriptor;                  // :575
pub fn messages(&self) -> &[MessageDescriptor];                                // :601
pub fn services(&self) -> &[ServiceDescriptor];                                // :613
pub fn service_by_name(&self, full_name: &str) -> Option<&ServiceDescriptor>;  // :619
pub fn extensions_of(&self, m: MessageIndex) -> impl Iterator<Item = &ExtensionDescriptor>; // :675
pub fn extension_for(&self, /* extendee, number */) -> Option<&ExtensionDescriptor>;        // :665
pub fn files(&self) -> &[FileDescriptorProto];                                 // :704
pub fn file_by_name(&self, name: &str) -> Option<&FileDescriptorProto>;        // :710
pub fn file_containing_symbol(&self, full_name: &str) -> Option<&FileDescriptorProto>; // :723
```

`PoolError` (`pool.rs:62`) is a `#[non_exhaustive]` enum with 14 variants
(`Decode`, `MissingTypeName`, `UnresolvedTypeName`, `WrongTypeKind`, `DuplicateName`,
`TooManyFields`, `DuplicateFieldNumber`, `DuplicateFieldName`, `InvalidOneofIndex`,
`InvalidFieldNumber`, `MalformedMapEntry`, `DuplicateExtensionNumber`, `DuplicateMethodName`,
`DuplicateEnumValueName`). It implements `Display` and `std::error::Error` — map it to an Elixir
`{:error, binary}` via `to_string`.

### Send + Sync — **VERIFIED BY COMPILATION**

`fn assert_send_sync<T: Send + Sync + 'static>()` instantiated for `DescriptorPool`,
`MessageDescriptor`, `FieldDescriptor`, `DynamicMessage`, `Value`, and `Arc<DescriptorPool>`
compiles and runs against buffa v0.9.1. Structurally: the pool is `Vec`/`BTreeMap`/`String`/`Box`
only (`pool.rs:214-247`), and `DynamicMessage` is
`{ Arc<DescriptorPool>, MessageIndex, BTreeMap<u32, Value>, UnknownFields }`
(`buffa-descriptor/src/reflect/dynamic.rs:53`) using `alloc::sync::Arc` (`dynamic.rs:18`), not `Rc`.

Rustler's requirement (https://docs.rs/rustler/0.38.0/rustler/trait.Resource.html) is
`Sized + Send + Sync + 'static`, and `ResourceArc<T> where T: Resource`
(https://docs.rs/rustler/0.38.0/rustler/struct.ResourceArc.html). So:

```rust
#[derive(rustler::Resource)] // or impl Resource + #[rustler::resource_impl]
struct PoolRes {
    pool: std::sync::Arc<buffa_descriptor::DescriptorPool>,
}
// ResourceArc::new(PoolRes { pool }) -> encodes as an opaque Elixir term
```

**Caveat:** `MessageIndex` is `pub struct MessageIndex(pub(crate) u32)` (`desc.rs:52`) — opaque, no
public constructor, no accessor. You cannot hand it to Elixir as an integer. Either call
`pool.message_index(name)` per NIF invocation (a `BTreeMap<String, _>` probe) or keep a
`Vec<MessageIndex>` in the resource and expose its position as the Elixir-side handle.

### Reading a dynamic message — `buffa-descriptor/src/reflect/`

```rust
// dynamic.rs:128 / :141 / :262 / :277
impl DynamicMessage {
    pub fn new(pool: Arc<DescriptorPool>, msg_idx: MessageIndex) -> Self;
    pub fn new_by_name(pool: Arc<DescriptorPool>, full_name: &str) -> Option<Self>;
    pub fn decode(pool: Arc<DescriptorPool>, msg_idx: MessageIndex, bytes: &[u8])
        -> Result<Self, buffa::DecodeError>;
    pub fn merge(&mut self, bytes: &[u8]) -> Result<(), buffa::DecodeError>;

    pub fn field_by_number(&self, number: u32) -> Option<&Value>;          // :947
    pub fn field_by_number_mut(&mut self, number: u32) -> Option<&mut Value>; // :989
    pub fn field_mut(&mut self, field: &FieldDescriptor) -> Option<&mut Value>; // :1013
    pub fn unknown_fields(&self) -> &buffa::UnknownFields;                 // :1032
    pub fn pool(&self) -> &Arc<DescriptorPool>;                            // :148
    pub fn message_index(&self) -> MessageIndex;                           // :154
}
```

**Enumeration exists.** `ReflectMessage` (`buffa-descriptor/src/reflect/message.rs`) is the walk API:

```rust
pub trait ReflectMessage {
    fn message_descriptor(&self) -> &MessageDescriptor;
    fn pool(&self) -> &alloc::sync::Arc<DescriptorPool>;
    fn get(&self, field: &FieldDescriptor) -> ValueRef<'_>;
    fn has(&self, field: &FieldDescriptor) -> bool;
    fn for_each_set(&self, f: &mut dyn FnMut(&FieldDescriptor, ValueRef<'_>));
    fn unknown_fields(&self) -> &buffa::UnknownFields;                     // defaulted
    fn which_oneof(&self, oneof: &OneofDescriptor) -> Option<&FieldDescriptor>; // defaulted
    fn to_dynamic(&self) -> DynamicMessage;
}
```

`for_each_set` hands you `(&FieldDescriptor, ValueRef)` per set field — number, name, json_name,
cardinality (`FieldKind`), presence, and value all in one callback. It iterates the internal
`BTreeMap<u32, Value>`, so **fields arrive in ascending field-number order**, extensions interleaved
with declared fields (`dynamic.rs:1279-1292`). Unknown fields are excluded by design.

`FieldDescriptor` accessors (`buffa-descriptor/src/desc.rs:171-273`):

```rust
pub fn name(&self) -> &str;                     // proto name
pub fn json_name(&self) -> &str;                // lowerCamelCase or [json_name=]
pub fn number(&self) -> u32;
pub fn kind(&self) -> FieldKind;                // Copy
pub fn presence(&self) -> buffa::editions::FieldPresence; // Explicit | Implicit | LegacyRequired
pub fn is_packed(&self) -> bool;
pub fn is_delimited(&self) -> bool;             // group-style framing
pub fn oneof_index(&self) -> Option<u16>;       // includes proto3 synthetic oneofs
pub fn enum_type(&self) -> Option<buffa::editions::EnumType>; // Open | Closed, field-scoped
pub fn options(&self) -> Option<&FieldOptions>;
```

`FieldKind` / `SingularKind` / `ScalarType` (`desc.rs:64-148`) — the type × cardinality × map-entry
flattening that drives the walk:

```rust
pub enum FieldKind {
    Singular(SingularKind),
    List(SingularKind),
    Map { key: ScalarType, value: SingularKind },
}
pub enum SingularKind { Scalar(ScalarType), Enum(EnumIndex), Message(MessageIndex) }
pub enum ScalarType {
    Double, Float, Int64, Uint64, Int32, Fixed64, Fixed32, Bool, String, Bytes,
    Uint32, Sfixed32, Sfixed64, Sint32, Sint64,
}
```

Values (`buffa-descriptor/src/reflect/value.rs`) — both variant sets are documented as **closed**
("will not gain new variants. Exhaustive matching is safe", `value.rs:44`):

```rust
pub enum Value {                     // owned
    Bool(bool), I32(i32), I64(i64), U32(u32), U64(u64), F32(f32), F64(f64),
    String(String), Bytes(Vec<u8>), EnumNumber(i32),
    Message(DynamicMessage), List(Vec<Value>), Map(MapValue),
}
pub enum ValueRef<'a> {              // borrowed; <= 32 bytes, asserted by a const block
    Bool(bool), I32(i32), I64(i64), U32(u32), U64(u64), F32(f32), F64(f64),
    String(&'a str), Bytes(&'a [u8]), EnumNumber(i32),
    Message(ReflectCow<'a>),         // Deref -> &dyn ReflectMessage
    List(&'a dyn ReflectList),
    Map(&'a dyn ReflectMap),
}
impl Value   { pub fn as_ref(&self) -> ValueRef<'_>; }
impl ValueRef<'_> { pub fn to_owned(&self) -> Value; }   // deep-clones lists/maps

pub trait ReflectList {
    fn len(&self) -> usize;
    fn get(&self, idx: usize) -> Option<ValueRef<'_>>;
    fn for_each(&self, f: &mut dyn FnMut(ValueRef<'_>));   // wire order
}
pub trait ReflectMap {
    fn len(&self) -> usize;
    fn get(&self, key: &MapKey) -> Option<ValueRef<'_>>;
    fn get_str(&self, key: &str) -> Option<ValueRef<'_>>;
    fn for_each(&self, f: &mut dyn FnMut(MapKeyRef<'_>, ValueRef<'_>));  // order unspecified
}
pub enum MapKey    { Bool(bool), I32(i32), I64(i64), U32(u32), U64(u64), String(String) }
pub enum MapKeyRef<'a> { Bool(bool), I32(i32), I64(i64), U32(u32), U64(u64), String(&'a str) }
```

Enum name resolution: `Value::EnumNumber(i32)` carries the raw number only. Resolve via the
field's `SingularKind::Enum(EnumIndex)` →
`pool.enumeration(idx).value(n) -> Option<&EnumValueDescriptor>` → `.name()` (`desc.rs:473, :500`).
`EnumDescriptor::enum_type()` (`desc.rs:464`) gives the enum's declared openness;
`FieldDescriptor::enum_type()` gives the effective, field-scoped one — use the latter.

### Writing a dynamic message

```rust
pub trait ReflectMessageMut: ReflectMessage {
    fn try_set(&mut self, field: &FieldDescriptor, value: Value) -> Result<(), ReflectError>;
    fn set(&mut self, field: &FieldDescriptor, value: Value);            // PANICS on error
    fn try_clear(&mut self, field: &FieldDescriptor) -> Result<(), ReflectError>;
    fn clear(&mut self, field: &FieldDescriptor);                        // PANICS on error
}

// buffa-descriptor/src/reflect/message.rs:32
pub enum ReflectError {
    FieldNotMember  { message: String, field_name: String, number: u32 },
    WrongValueKind  { message: String, field_name: String, number: u32,
                      expected: String, actual: String },
}
```

**Use `try_set` / `try_clear` exclusively in the NIF.** `set`/`clear` are
`self.try_set(..).unwrap_or_else(|err| panic!("{err}"))` (`dynamic.rs:1322, :1333`), and since
buffa 0.8.0 that check is enforced in release builds too (CHANGELOG:143). `try_set` validates
descriptor membership *and* runtime value shape, including repeated elements, map keys/values, and
nested message types (CHANGELOG:149). Confirmed live — passing `Value::String` to an enum field
returns:

```
WrongValueKind { message: "reflect.test.Containers", field_name: "color", number: 6,
                 expected: "enum reflect.test.Color", actual: "string" }
```

`try_set` on a oneof member automatically clears its siblings (`dynamic.rs:1310-1316`).

Encode (`dynamic.rs:797-891`):

```rust
pub fn encode(&self, buf: &mut impl buffa::EncodeSink);                       // PANICS > 2 GiB
pub fn try_encode(&self, buf: &mut impl buffa::EncodeSink) -> Result<(), buffa::EncodeError>;
pub fn encode_to_vec(&self) -> Vec<u8>;                                       // PANICS > 2 GiB
pub fn try_encode_to_vec(&self) -> Result<Vec<u8>, buffa::EncodeError>;       // use this
pub fn encoded_len(&self) -> usize;                                           // never panics
```

### JSON — canonical proto3, through the pool

Behind `buffa-descriptor` features `reflect` **and** `json`
(`buffa-descriptor/src/reflect/json.rs:215-278`):

```rust
pub fn from_json(pool: Arc<DescriptorPool>, msg_idx: MessageIndex, json: &str)
    -> Result<Self, serde_json::Error>;
pub fn from_json_ignoring_unknown(pool: Arc<DescriptorPool>, msg_idx: MessageIndex, json: &str)
    -> Result<Self, serde_json::Error>;
pub fn to_json(&self) -> Result<String, serde_json::Error>;

pub struct DynamicMessageSeed { /* .. */ }              // json.rs:293
impl DynamicMessageSeed {
    pub fn new(pool: Arc<DescriptorPool>, msg_idx: MessageIndex) -> Self;
    pub fn ignore_unknown_fields(mut self, ignore: bool) -> Self;
}
impl<'de> serde::de::DeserializeSeed<'de> for DynamicMessageSeed { type Value = DynamicMessage; }
impl serde::Serialize for DynamicMessage { /* json.rs:42 */ }
```

Well-known types are special-cased reflectively by `full_name` (Timestamp RFC3339, Duration `"3.5s"`,
FieldMask camelCase, bytes base64, `Any` `@type` expansion) — `json.rs:9-20`. Extensions serialize as
`"[pkg.ext]"` keys (`json.rs:56-69`). `from_json_ignoring_unknown` is the Connect-gateway-friendly
mode.

**Conformance coverage:** `conformance/run-conformance.sh:69-77` runs a `BUFFA_VIA_REFLECT=1` suite
that routes the corpus through `DynamicMessage`, `--maximum_edition 2024`, and
`conformance/known_failures_reflect.txt` is **empty**. `conformance/src/main.rs:230-280` shows that
run handles **both** protobuf and JSON input and output (the prose comment above it saying
"only binary→binary" is stale relative to the code).

### Editions feature resolution — yes, on the dynamic path

`buffa-descriptor/src/features.rs` implements the resolver ("matching the algorithm in protobuf's
C++ `FeatureResolver`", `features.rs:1-11`), and `pool.rs:1-9` states edition features
"are resolved at build time, so every `FieldDescriptor` carries final values and consumers never
need to walk a `FeatureSet` chain." `features.rs:64-78` maps `EDITION_PROTO2`/`EDITION_LEGACY`,
`EDITION_PROTO3`, and `EDITION_2023`/`EDITION_2024` to their default `ResolvedFeatures`; unknown or
`*_TEST_ONLY` editions fall back to 2023 defaults rather than panicking. Resolution covers
`field_presence`, `repeated_field_encoding` (packed vs expanded), `message_encoding` (delimited /
groups), `enum_type` (open vs closed), `json_format`, and `utf8_validation`.

### Representation of the awkward cases

| Construct | Representation | Cite |
|---|---|---|
| `map<K,V>` | `FieldKind::Map { key: ScalarType, value: SingularKind }`; `Value::Map(MapValue)` — a sorted, deduped `Vec<(MapKey, Value)>`, last-write-wins on duplicate wire entries | `desc.rs:142`, `value.rs:283-330` |
| `oneof` | Members are ordinary fields with `oneof_index() -> Option<u16>`; `MessageDescriptor::oneofs()` gives `OneofDescriptor { name(), field_indices() -> &[u16], is_synthetic() }`; `ReflectMessage::which_oneof(&OneofDescriptor) -> Option<&FieldDescriptor>` | `desc.rs:229, :380-419`, `message.rs` |
| proto3 `optional` | A **synthetic** oneof with exactly one member; `is_synthetic() == true`; presence is `Explicit` | `desc.rs:417`, `message.rs` `which_oneof` docs |
| Explicit presence | `FieldPresence::{Explicit, Implicit, LegacyRequired}`; `has()` = "was written" for Explicit, "is non-default" for Implicit, "non-empty" for containers | `buffa/src/editions.rs:31`, `dynamic.rs:1257-1277` |
| Groups | **Not a separate kind.** `TYPE_GROUP` becomes `SingularKind::Message` with `is_delimited() == true`; wire framing handled inside the codec | `pool.rs:1308-1310`, `desc.rs:220` |
| Extensions | First-class: `pool.extension_by_name` / `extensions_of` / `extension_for`; `ExtensionDescriptor::field() -> &FieldDescriptor`, `json_key() -> &str`. `for_each_set` visits them alongside declared fields (protobuf-go `Message.Range` semantics) | `pool.rs:644-720`, `dynamic.rs:1279-1284` |
| Packed vs unpacked | `FieldDescriptor::is_packed()`, resolved from editions features. Decode accepts both framings regardless | `desc.rs:212`, `dynamic.rs:494` |
| Unknown fields | Preserved on binary decode and re-emitted on encode, appended in arrival order. `unknown_fields() -> &UnknownFields`, iterating `UnknownField { number: u32, data: UnknownFieldData }` where data is `Varint(u64) \| Fixed64(u64) \| Fixed32(u32) \| LengthDelimited(Vec<u8>) \| Group(UnknownFields)`. **Read-only** — no `unknown_fields_mut`. JSON drops them | `dynamic.rs:1032`, `buffa/src/unknown_fields.rs:126-169`, `json.rs` |
| Closed-enum unknown values | Routed to unknown fields, not `Value::EnumNumber` — matching the spec and the generated decoder — in singular, oneof, extension, packed, unpacked, and map-value contexts | CHANGELOG:169 |
| `Any` | `pub fn unpack_any(&self) -> Result<DynamicMessage, AnyError>` / `pub fn pack_any(&self) -> Result<DynamicMessage, AnyError>`. `AnyError::{NotAny, MissingTypeUrl, UnknownType, AnyNotRegistered, Decode, MessageTooLarge}`. The inner type **must be in the same pool** | `dynamic.rs:1056, :1105, :1168` |
| Custom options | `descriptor.options()` returns the raw options struct with custom options on its unknown fields; `DynamicMessage::from_options(pool, opts) -> Option<Self>` re-reads them reflectively, then `pool.extension_by_name("my.pkg.opt")` + `.get(ext.field())` | `dynamic.rs:1151`, `desc.rs:271` |
| Services | `ServiceDescriptor { full_name(), methods(), method(name) }`, `MethodDescriptor { name(), input() -> MessageIndex, output() -> MessageIndex, is_client_streaming(), is_server_streaming(), options() }` — everything the dispatch table needs | `desc.rs:537-637` |

**Gap:** there is no `FieldDescriptor::default_value()`. proto2 explicit `[default = ...]` does not
survive into the linked descriptor — `get()` on an absent field returns the *type* zero
(`default_scalar_value`, `dynamic.rs:1820-1832`). The declared default is reachable only from the
raw `pool.files()` → `FieldDescriptorProto.default_value`. Grep of `desc.rs` and `pool.rs` for
`default_value` returns zero hits.

## Decode walk sketch

The walk is one pass driven by `for_each_set`; the descriptor comes free in the callback. Nested
messages recurse through `ValueRef::Message(ReflectCow)`, which `Deref`s to `&dyn ReflectMessage`.

```rust
// Encoder is rustler's; Term<'a> is env-lifetime-bound, so build bottom-up and
// return Term, never store it.
fn walk<'a>(env: Env<'a>, msg: &dyn ReflectMessage) -> Term<'a> {
    let md = msg.message_descriptor();
    let mut keys: Vec<Term<'a>> = Vec::new();
    let mut vals: Vec<Term<'a>> = Vec::new();

    msg.for_each_set(&mut |fd: &FieldDescriptor, vr: ValueRef<'_>| {
        keys.push(rustler::Atom::from_str(env, fd.name()).unwrap().encode(env)); // or a binary
        vals.push(value_term(env, fd.kind(), vr, msg.pool()));
    });

    // Unknown fields are NOT in for_each_set. Carry them as an opaque binary so an
    // encode round-trip can reinstall them (see Risks).
    let unknown = msg.unknown_fields();
    if !unknown.is_empty() {
        let mut buf = Vec::with_capacity(unknown.encoded_len());
        unknown.write_to(&mut buf);
        keys.push(atoms::__unknown__().encode(env));
        vals.push(buf.encode(env));                    // Elixir binary
    }

    // %{__struct__: Mod, ...} or a plain map keyed by field name
    Term::map_from_arrays(env, &keys, &vals).unwrap()
}

fn value_term<'a>(env: Env<'a>, kind: FieldKind, vr: ValueRef<'_>,
                  pool: &Arc<DescriptorPool>) -> Term<'a> {
    match (kind, vr) {
        (FieldKind::List(sk), ValueRef::List(l)) => {
            let mut out = Vec::with_capacity(l.len());
            l.for_each(&mut |e| out.push(singular(env, sk, e, pool)));   // wire order preserved
            out.encode(env)
        }
        (FieldKind::Map { value: vk, .. }, ValueRef::Map(m)) => {
            let mut ks = Vec::with_capacity(m.len());
            let mut vs = Vec::with_capacity(m.len());
            m.for_each(&mut |k: MapKeyRef<'_>, v| {
                ks.push(map_key_term(env, k));
                vs.push(singular(env, vk, v, pool));
            });
            Term::map_from_arrays(env, &ks, &vs).unwrap()
        }
        (FieldKind::Singular(sk), v) => singular(env, sk, v, pool),
        _ => unreachable_defensive(env),   // shape/descriptor disagreement; never panic
    }
}

fn singular<'a>(env: Env<'a>, sk: SingularKind, v: ValueRef<'_>,
                pool: &Arc<DescriptorPool>) -> Term<'a> {
    match v {
        ValueRef::Bool(b)   => b.encode(env),
        ValueRef::I32(i)    => (i as i64).encode(env),
        ValueRef::I64(i)    => i.encode(env),
        ValueRef::U32(u)    => (u as u64).encode(env),
        ValueRef::U64(u)    => u.encode(env),          // > 2^63 still fits an Elixir bignum
        ValueRef::F32(f)    => (f as f64).encode(env), // NaN/Inf have no Elixir float — see Risks
        ValueRef::F64(f)    => f.encode(env),
        ValueRef::String(s) => s.encode(env),          // -> Elixir binary, one copy
        ValueRef::Bytes(b)  => b.encode(env),          // -> Elixir binary, one copy
        ValueRef::EnumNumber(n) => match sk {
            SingularKind::Enum(ei) => match pool.enumeration(ei).value(n) {
                Some(evd) => atom_or_binary(env, evd.name()),
                None      => (n as i64).encode(env),   // open enum, unknown value
            },
            _ => (n as i64).encode(env),
        },
        ValueRef::Message(cow) => walk(env, &*cow),    // ReflectCow: Deref<Target = dyn ReflectMessage>
        ValueRef::List(_) | ValueRef::Map(_) => unreachable_defensive(env),
    }
}
```

The encode direction mirrors it, driven by `MessageDescriptor::field_by_name` +
`FieldDescriptor::kind()` to build `Value`s, then `try_set` per field, then `try_encode_to_vec`.
To reinstall unknown fields after rebuilding from Elixir terms: `msg.merge(&unknown_bytes)?` —
`UnknownFields::write_to` and `DynamicMessage::merge` are both public, and merge re-routes
unrecognized numbers back to `unknown`. (Composed from public primitives; buffa does not document
this as a supported idiom — mark it a repo-local invariant and cover it with a round-trip test.)

Rustler type mapping: `Binary<'a>` → `&[u8]` for inbound wire bytes;
`Vec<u8>`/`&[u8]`/`&str`/`String` all `Encoder` to Elixir binaries;
`Term::map_from_arrays(env, &[Term], &[Term]) -> NifResult<Term>` for maps;
`ResourceArc<PoolRes>` for the pool handle;
`#[nif(schedule = "DirtyCpu")]` for anything past ~1 ms
(https://docs.rs/rustler/0.38.0/rustler/attr.nif.html) — pool construction certainly, and any
message large enough to matter.

## Risks

1. **`DynamicMessage::decode` takes no `DecodeOptions`.** `dynamic.rs:277-285` hardcodes
   `RECURSION_LIMIT` (100), `DEFAULT_UNKNOWN_FIELD_LIMIT` (1,000,000), and
   `DEFAULT_ELEMENT_MEMORY_LIMIT` (32 MiB) — `buffa/src/message.rs:26, :46, :77`. A legitimate
   large request that materializes >32 MiB of repeated-message / string / bytes / map elements
   fails with `DecodeError::ElementMemoryLimitExceeded` and there is **no knob**. Tracked upstream
   as [buffa#359](https://github.com/anthropics/buffa/issues/359), open. Generated (non-dynamic)
   decoders *do* accept options — this is a dynamic-path-only limitation.
2. **The JSON path is bounded by nothing.** `serde_json` runs straight into the seed; none of the
   decode limits apply. buffa states this explicitly (CHANGELOG:30, `docs/guide.md:1098`) and tracks
   it as [buffa#330](https://github.com/anthropics/buffa/issues/330), open. For Connect's JSON codec
   the NIF must impose its own byte cap on the request body *before* calling `from_json`.
   `serde_json`'s own 128-level recursion limit still applies (returns `Err`, does not overflow the
   stack) — UNVERIFIED against buffa's code specifically, since buffa adds no depth guard of its own.
3. **Panic surface — small, and every panicking call has a `try_` twin.** Complete audit of
   `buffa-descriptor/src`:
   - `ReflectMessageMut::set` / `clear` → `panic!("{err}")` on a bad descriptor or value shape
     (`dynamic.rs:1322, :1333`). **Use `try_set` / `try_clear`.**
   - `encode` / `encode_to_vec` → panic past `MAX_MESSAGE_BYTES` (2 GiB − 1)
     (`dynamic.rs:797, :843`). **Use `try_encode` / `try_encode_to_vec`.**
   - `from_message` → `.expect(..)` on a descriptor/codegen mismatch (`dynamic.rs:922`). Not needed
     on the dynamic path.
   - `get` / `has` → `debug_assert!` only (`dynamic.rs:1245, :1257`). In release, a foreign
     descriptor silently reads the wrong field. Only pass descriptors resolved from the same pool —
     which the `for_each_set` walk does by construction.
   - `pool.rs` — five `.expect("… fits in u32")` on pool-index construction (`:751, :791, :1082,
     :1148`) and one `.expect("enum registered in pass 1")` (`:1008`). Only reachable past 4 billion
     symbols.
   - `json.rs` — two `.expect("has() ⇒ field is present")` (`:55, :67`), an invariant of the same
     function.
   - **Zero `unsafe`** in `buffa-descriptor/src` (the only two hits are the word appearing in
     comments). `buffa` core has 31 `unsafe` occurrences across `type_registry.rs`, `types.rs`,
     `extension_registry.rs`, `size_cache.rs`, `any_registry.rs`, `view.rs` — none on the
     `DynamicMessage` path we would use, though this is an audit-by-file-name, not line-by-line:
     mark **partly UNVERIFIED**.
   - Recursion is bounded at depth 100 on binary decode, so recursive `Drop` of a nested
     `DynamicMessage` cannot overflow the stack either.
4. **A panic does not kill the BEAM — but check `panic = "abort"`.** Rustler's `#[nif]` macro wraps
   the body in `std::panic::catch_unwind` (`rustler_codegen/src/nif.rs:82`) and `handle_nif_result`
   converts an uncaught payload into `NifReturned::Raise(nif_panicked)`
   (`rustler/src/codegen_runtime.rs:120-142`). So the issue's premise ("a panic in a NIF takes the
   whole VM down") is **false for Rustler under the default unwind panic strategy**. It becomes true
   if the crate is built with `panic = "abort"` — pin `[profile.release] panic = "unwind"` in the
   NIF crate and treat that as a release invariant.
5. **API volatility is real: 9 breaking minors in 5 months.** v0.1.0 2026-03-07 → v0.9.1 2026-07-23,
   with breaking changes at every `0.x.0` (`CHANGELOG.md`, `gh api .../releases`). Reflection
   landed in **0.7.0 (2026-05-28)** — roughly 3 months old, the youngest part of the surface. The
   descriptor/reflect API specifically has churned: `set`/`clear` became release-validated and
   panicking in 0.8.0 (CHANGELOG:143); `try_set`/`try_clear` were *added* in 0.8.0 (CHANGELOG:87);
   encode gained the 2 GiB panic plus `try_*` twins in 0.9.0 (CHANGELOG:147); `try_set` gained
   value-shape validation in 0.9.0 (CHANGELOG:149); cross-pool `set` adoption changed in 0.9.0
   (CHANGELOG:157); `DescriptorPool` gained `Clone` in 0.8.0 (CHANGELOG:85). **Pin `=0.9.1`
   exactly** and budget a real upgrade pass per minor. Note `DESIGN.md:700` scopes its stability
   promise to "the `Message` trait and core types" — reflection is not covered by it.
6. **Zero-copy does not survive.** `ValueRef::String(&str)` / `Bytes(&[u8])` borrow the
   `DynamicMessage`'s owned `String`/`Vec<u8>`, which the decoder already allocated
   (`Value::String(String)`, `value.rs:47`). Encoding to an Elixir binary copies again. So a decode
   is: wire → owned `Value` tree → Elixir terms. Two copies, not zero. This confirms the map's
   standing warning — the NIF is a correctness play, not a speed play.
7. **`PartialEq for DynamicMessage` compares pools by `Arc::ptr_eq`** (`dynamic.rs:102-122`), and
   unknown fields by *count*, not contents. Do not use `==` for anything semantic; compare
   re-encoded bytes.
8. **`DescriptorPool::decode`'s own element-memory bound** trips on schemas of "a few hundred
   `.proto` files" (`pool.rs:270-276`, `tests/pool_decode_limits.rs`). Since our `FileDescriptorSet`
   comes from the user's own build and is trusted, load it with
   `decode_with_options(bytes, &DecodeOptions::new().with_element_memory_limit(usize::MAX))`.
9. **`add_file_descriptor_set` deep-clones the whole pool per call** that introduces new files
   (`pool.rs:333-352`). Batch every file into one `FileDescriptorSet` at boot.
10. **NaN / ±Inf floats have no Elixir representation.** `ValueRef::F32`/`F64` can carry them
    (proto3 JSON spells them `"NaN"`, `"Infinity"`); Erlang floats cannot. Decide the mapping
    (atoms `:nan` / `:infinity` / `:neg_infinity`, or a tagged tuple) before writing the codec.
11. **`ReflectMap::for_each` iteration order is unspecified** by contract (`value.rs:190-193`), even
    though the bridge-mode `MapValue` happens to be key-sorted. Do not rely on it.
12. **connect-rust is not a precedent for this usage.** It depends on `buffa-descriptor` with
    `reflect` only in `connectrpc-reflection` (`connectrpc-reflection/Cargo.toml:31`), purely for
    the gRPC server-reflection service (`connectrpc-reflection/src/reflector.rs`). Its codecs use
    *generated* buffa types. Nobody upstream is running `DynamicMessage` as the primary codec on a
    hot path — the conformance suite is the only precedent, and it is a strong one.

## Recommendation

**Proceed with the dynamic-pool design; do not fall back to per-proto Rust codegen.** Every
load-bearing capability is present and verified against v0.9.1: runtime pool construction from
`FileDescriptorSet` bytes, `Send + Sync + 'static` for `ResourceArc`, single-pass field enumeration
via `for_each_set`, checked writes via `try_set`, canonical JSON both directions through the same
pool, editions feature resolution on the dynamic path, and a clean conformance run with an empty
known-failures list at `--maximum_edition 2024`.

Build it with these five rules baked in from the first commit: (1) `try_*` variants only — `set`,
`clear`, `encode`, and `encode_to_vec` never appear in the NIF; (2) pin `buffa-descriptor = "=0.9.1"`
with features `["reflect", "json", "std"]` and treat a minor bump as a scheduled task; (3) pin
`[profile.release] panic = "unwind"` so Rustler's `catch_unwind` stays effective; (4) impose a
byte cap on JSON input in Elixir before it reaches the NIF, since buffa applies none; (5)
`#[nif(schedule = "DirtyCpu")]` on pool construction and on encode/decode.

The one thing worth watching rather than designing around is the un-tunable 32 MiB element-memory
budget on `DynamicMessage::decode` (buffa#359). If a user hits it there is no workaround short of
patching buffa, so surface that error distinctly rather than folding it into a generic decode
failure — and consider filing a `+1` on the upstream issue.

## Prototype

`DescriptorPool` + `DynamicMessage` were exercised end-to-end against buffa v0.9.1 using buffa's own
checked-in `protoc` fixture (`buffa-descriptor/tests/protos/reflect_test.fds`, from
`reflect_test.proto`). Compiled and ran clean. It proved, in one program: `Send + Sync + 'static`
for all five types; runtime pool build (13 messages); service/method enumeration with streaming
flags for all four RPC cardinalities; dynamic construction of repeated / map / enum / nested-message
fields via `try_set`; a `WrongValueKind` error instead of a panic on a type mismatch; binary encode;
a `for_each_set` decode walk producing a nested term tree with enum numbers resolved to names;
`to_json` emitting `{"packedInts":[1,2,3],"strings":["a","b"],"tags":{"k":7},"nested":{"id":"x1","value":42},"color":"GREEN"}`;
a JSON round-trip comparing equal; `which_oneof` returning the last-set member after sibling
auto-clear; unknown-field preservation across decode/re-encode; and presence semantics
(`f_int32 = 0` implicit → `has() == false`, omitted from JSON; `f_opt = 0` explicit → `has() == true`,
emitted as `{"fOpt":0}`).
