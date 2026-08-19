# Does elixir-protobuf already solve protobuf editions?

## Verdict

**No.** `elixir-protobuf/protobuf` has zero editions support: its `protoc` plugin does not
advertise `FEATURE_SUPPORTS_EDITIONS`, so `protoc` hard-refuses any `edition = "2023";` file
before codegen even starts, and there is no feature-resolution code anywhere in the library —
`syntax` is a two-valued `:proto2 | :proto3` atom threaded through the DSL and the encoders.
Its conformance story is real but scoped: it passes the binary/JSON/textproto suites for
proto2 and proto3, and the editions suites are silently **not run** because the runner is
invoked without `--maximum_edition`. `ahamez/protox` is strictly further behind — no editions,
no JSON, no textproto.

---

## 1. Editions 2023 / 2024 in `protoc-gen-elixir`: not accepted at all

The plugin declares exactly one capability bit:

`/lib/protobuf/protoc/cli.ex` (HEAD `86b6d01ad17198377fda264d7cacc204e4e726dc`, 2026-08-10):

```elixir
def supported_features() do
  # The only available feature is proto3 with optional fields.
  # This is backwards compatible with proto2 optional fields.
  Google.Protobuf.Compiler.CodeGeneratorResponse.Feature.value(:FEATURE_PROTO3_OPTIONAL)
end
```

It also never sets `minimum_edition` / `maximum_edition` on the `CodeGeneratorResponse` (the
response struct built in `main/1` sets only `file:` and `supported_features:`), even though
those fields exist in its own generated descriptor
(`lib/google/protobuf/compiler/plugin.pb.ex:83-85`).

`protoc` treats that as a hard error. From
[`src/google/protobuf/compiler/command_line_interface.cc`](https://raw.githubusercontent.com/protocolbuffers/protobuf/main/src/google/protobuf/compiler/command_line_interface.cc),
`CommandLineInterface::EnforceEditionsSupport` (~line 2830):

```cpp
if ((supported_features & CodeGenerator::FEATURE_SUPPORTS_EDITIONS) == 0) {
  std::cerr << absl::Substitute(
      "$0: is an editions file, but code generator $1 hasn't been "
      "updated to support editions yet.  Please ask the owner of this code "
      "generator to add support or switch back to proto2/proto3.\n\nSee "
      "https://protobuf.dev/editions/overview/ for more information.",
      fd->name(), codegen_name);
  return false;
}
```

The check fires for any file with `edition >= EDITION_2023` unless the user passes the
undocumented `--experimental_editions` escape hatch.

> Caveat: I could not execute `protoc --elixir_out` against an editions file in this
> environment (no `protoc` on PATH). The conclusion is read off `cli.ex` plus protoc's own
> enforcement code, not from an observed failure. **UNVERIFIED by execution.**

The Go reimplementation the repo now diffs against in CI (PR
[#444](https://github.com/elixir-protobuf/protobuf/pull/444), `TrogonStack/protoc-gen`) is in
exactly the same position — `cmd/protoc-gen-elixir/generator.go:569` emits
`SupportedFeatures: proto.Uint64(uint64(pluginpb.CodeGeneratorResponse_FEATURE_PROTO3_OPTIONAL))`,
and `descriptor.go:815` comments `// FeatureSet: no fixture sets it, always rendered nil
(editions support out of scope).`

## 2. Feature resolution: not implemented, not started

A case-insensitive grep for `edition` across the whole repo matches **two files only**, both
of them generated descriptor bindings:

- `lib/google/protobuf/descriptor.pb.ex`
- `lib/google/protobuf/compiler/plugin.pb.ex`

So the *types* exist — `Google.Protobuf.Edition` with `EDITION_2023`/`EDITION_2024`
(`descriptor.pb.ex:1-21`), `Google.Protobuf.FeatureSet` with `field_presence`, `enum_type`,
`repeated_field_encoding`, `utf8_validation`, `message_encoding`, `json_format`
(`descriptor.pb.ex:924-975`), and `FeatureSetDefaults` — but **nothing reads them**. There is
no resolution of the defaults → file → message → field inheritance chain, no
`FeatureSetDefaults` embedding, no per-field resolved-feature struct.

Instead the runtime carries a two-valued syntax flag:

- `lib/protobuf/message_props.ex:36` — `syntax: :proto2` (the struct default)
- `lib/protobuf/dsl.ex:248` — `syntax = Keyword.get(options, :syntax, :proto2)`
- `lib/protobuf/protoc/generator/message.ex:106` —
  `if syntax == :proto3 && f[:label] != "repeated", do: "", else: ...`

Concretely, per feature:

| Feature | State |
| --- | --- |
| `field_presence` | Only `:proto2` / `:proto3` / `proto3_optional` branches (`lib/protobuf/presence.ex`). No `IMPLICIT` / `EXPLICIT` / `LEGACY_REQUIRED` resolution. |
| `enum_type` | No `OPEN`/`CLOSED` resolution; openness is inferred from syntax. |
| `repeated_field_encoding` | `cal_packed(syntax)` in `lib/protobuf/dsl.ex:321` — syntax-driven, not feature-driven. |
| `utf8_validation` | No `VERIFY`/`NONE` switch. |
| `message_encoding` | `DELIMITED` (group encoding) is not supported at all — see the group textproto exemptions and the MessageSet exemptions in `conformance/exemptions.txt`. |
| `json_format` | No `ALLOW`/`LEGACY_BEST_EFFORT` switch. |

## 3. What PR #403 actually did

[PR #403 "Create Protobuf.Presence module"](https://github.com/elixir-protobuf/protobuf/pull/403)
(v0idpwn, opened 2025-04-13, merged 2025-04-15) is a **refactor**, not editions support. It
centralizes the encoders' existing skip/emit logic into one module and exposes
`Protobuf.Presence.field_presence/2` returning `:present | :not_present | :maybe`.

The author's own stated motivation is forward-looking, not delivered:

> "Presence rules become even more complex with protobuf editions and I'd like to add support
> for them soon, so this refactoring seems opportune"

That intent was never followed up. The resulting module's public spec pins the two legacy
syntaxes:

`lib/protobuf/presence.ex`:

```elixir
@spec get_field_presence(:proto2 | :proto3, term(), FieldProps.t()) :: presence()
```

The `:maybe` return value is itself a tell: the struct representation cannot distinguish an
absent proto2 field from one explicitly set to its declared default. Editions'
`field_presence = EXPLICIT` on a scalar requires exactly that distinction.

## 4. Canonical JSON: yes, genuinely good — for proto2/proto3

This part of the library is in solid shape and is backed by the real conformance runner.

- 64-bit ints as strings: `lib/protobuf/json/encode.ex:225,242,312` —
  `@int64_types ~w(int64 sint64 sfixed64 fixed64 uint64)a` and
  `encode_int64_types(value, _type) when is_integer(value), do: Integer.to_string(value)`.
- Field-name casing: `lib/protobuf/json/encode.ex:221` —
  `if opts[:use_proto_names], do: prop.name, else: prop.json_name`; the generator emits
  `json_name` only when it differs from the proto name
  (`lib/protobuf/protoc/generator/message.ex:353-358`).
- `Any`: `lib/protobuf/json/encode.ex:160-184` handles `@type`, the WKT-wrapped `"value"`
  form, the empty/raw `Any`, and the `google.protobuf.Empty`-in-`Any` special case.
- Well-known types: `Duration` (`encode.ex:64`), `Timestamp`, `Struct`, `FieldMask`, wrappers
  are all present under `lib/google/protobuf/`.

The single JSON exemption in the whole failure list is
`Recommended.Proto2.JsonInput.FieldNameExtension.Validator` (`conformance/exemptions.txt`).

## 5. textproto: yes, since v0.17.0

`lib/protobuf/text.ex`, added by
[PR #443 "Introduce textproto support"](https://github.com/elixir-protobuf/protobuf/pull/443)
(merged 2026-06-06) building on
[PR #398](https://github.com/elixir-protobuf/protobuf/pull/398). Shipped in v0.17.0 —
`CHANGELOG.md`: *"Add support for the `textproto` encoding in `Protobuf.Text`."*

It is partial. `conformance/text-exemptions.txt` exempts unknown-field printing, and the
textproto suite result below shows most of it is answered with `{:skipped, "unsupported
conformance test"}`.

## 6. The conformance suite IS run — but the editions half of it is silently skipped

This is the sharpest finding, and it cuts both ways.

**The good half.** The repo has a real, wired-up conformance harness: `mix conformance_test`
in `mix.exs`, the testee at `conformance/protobuf/runner.ex`, and two CI workflows —
`.github/workflows/main.yml` (job `conformance-test`, `--profile pinned`, protoc built from
the pinned dep) and `.github/workflows/latest_conformance.yml` (nightly cron at 09:00,
protoc + runner built from protobuf's `main` at HEAD).

Actual result from the most recent green nightly run,
[`32250715224`](https://github.com/elixir-protobuf/protobuf/actions/runs/32250715224)
(2026-08-19), against protobuf `main`:

```
CONFORMANCE SUITE PASSED: 2863 successes, 0 skipped, 8 expected failures, 0 unexpected failures.
CONFORMANCE SUITE PASSED: 5 successes, 437 skipped, 3 expected failures, 0 unexpected failures.
```

(first line = binary + JSON suite; second = text-format suite, where 437 of 445 tests are
answered `skipped`.)

**The bad half.** Grepping that entire 12,112-line CI log for the string `Editions` returns
**zero matches**. No editions test was ever sent.

The mechanism is in protobuf's own runner. In
[`conformance/binary_json_conformance_suite.cc`](https://raw.githubusercontent.com/protocolbuffers/protobuf/main/conformance/binary_json_conformance_suite.cc),
`BinaryAndJsonConformanceSuite::RunSuiteImpl()` (line 314):

```cpp
BinaryAndJsonConformanceSuiteImpl<TestAllTypesProto3>(this, /*run_proto3_tests=*/true);
BinaryAndJsonConformanceSuiteImpl<TestAllTypesProto2>(this, /*run_proto3_tests=*/false);
...
if (maximum_edition_ >= Edition::EDITION_2023) {
  BinaryAndJsonConformanceSuiteImpl<TestAllTypesProto3Editions>(this, true);
  BinaryAndJsonConformanceSuiteImpl<TestAllTypesProto2Editions>(this, false);
  if (!this->performance_) {
    RunDelimitedFieldTests();
    RunUnstableTests();
    RunUtf8ValidationTests();
  }
}
```

and `conformance/conformance_test.h:257` defaults it:

```cpp
Edition maximum_edition_ = Edition::EDITION_PROTO3;
```

`EDITION_PROTO3 = 999 < EDITION_2023 = 1000`, so the whole editions block is skipped unless
the runner is invoked with `--maximum_edition 2023`. The arg list elixir-protobuf builds in
`mix.exs` is:

```elixir
args = [
  "--enforce_recommended",
  "--failure_list", failure_list,
  "--text_format_failure_list", "conformance/text-exemptions.txt",
  "./conformance/runner.sh"
]
```

No `--maximum_edition`. And even if it were passed, the testee could not answer: its type
dispatch in `conformance/protobuf/runner.ex` has no clause for the editions message types and
no catch-all —

```elixir
defp to_test_proto_type("protobuf_test_messages.proto3.TestAllTypesProto3"), do: ...
defp to_test_proto_type("protobuf_test_messages.proto2.TestAllTypesProto2"), do: ...
defp to_test_proto_type("conformance.FailureSet"), do: Conformance.FailureSet
defp to_test_proto_type(""), do: ProtobufTestMessages.Proto3.TestAllTypesProto3
```

— and it could not even be given one, because `mix.exs`'s `gen_google_test_protos` generates
only `test_messages_proto2.proto` and `test_messages_proto3.proto`; the editions test messages
cannot be generated at all, per §1.

**So: the editions conformance suite has never been run against elixir-protobuf.** That is the
absence-of-evidence finding, and it is unambiguous — a zero-match grep over the CI log of the
most recent green run.

## 7. Maintenance picture

- **Health: alive and improving.** Repo pushed 2026-08-19; 903 stars; not archived. v0.17.0
  released on Hex 2026-06-08 (hex.pm API), after v0.16.1 on 2026-06-04 and v0.16.0 on
  2026-01-09. A security advisory (GHSA-rv48-qqj5-crxg, unbounded decode recursion) was fixed
  promptly in v0.16.1.
- **Bus factor: effectively one.** Commits since 2025-08-19: `whatyouhide` 35, `yordis` 8,
  `ypconstante` 3, then four contributors with 1 each.
- **Median time to merge: ~9 days** across the last 20 merged PRs (my calculation from the
  GitHub PR API `created_at`/`merged_at`; distribution is bimodal — several merged within
  hours by the maintainer, and a long tail of 65/105/173/230-day outside contributions).
- **Open editions issues or PRs: none.** `gh search issues --repo elixir-protobuf/protobuf
  "editions"` returns `[]`, and a full listing of all 446 issues+PRs shows no editions item.
  Nobody has even filed the request.
- Currently one open PR, [#446](https://github.com/elixir-protobuf/protobuf/pull/446)
  ("Harden latest-conformance CI test").

The trajectory since ~2024-12 is a deliberate conformance-hardening campaign (issues #433-#438
were all filed as "Conformance: ..." and closed). Editions is simply not on that list.

## 8. `ahamez/protox` is further behind, not further ahead

At HEAD `c792d70784f05ed20ab8f405a1499736055e6bfb` (v2.0.10, released on Hex 2026-08-14):

- **Zero occurrences of the string `edition`** anywhere in the repo (case-insensitive, all
  file types, excluding `.git`).
- The schema parser has no editions branch and would raise on one —
  `lib/protox/parse.ex:45-49`:

  ```elixir
  syntax =
    case descriptor.syntax do
      "proto3" -> :proto3
      "proto2" -> :proto2
      "" -> :proto2
    end
  ```

  An editions `FileDescriptorProto` carries `syntax: "editions"`, which hits no clause →
  `CaseClauseError`. (Code-evident; **UNVERIFIED by execution.**) Note protox is not a `protoc`
  plugin — `lib/protox/protoc.ex:29` shells out with `--include_imports -o <descriptor_set>` —
  so protoc's `EnforceEditionsSupport` gate does not protect it; it would get the descriptor
  and then fail in its own parser.
- **No JSON and no textproto.** `ls lib/protox/` has no JSON module, and the conformance
  escript explicitly refuses both: `conformance/protox/conformance/escript.ex:90-117` returns
  `{:skipped, "SKIPPED"}` for `{_, {:json_payload, _}}`, `{:JSON, _}`, `{_, {:text_payload, _}}`,
  and `{:TEXT_FORMAT, _}`. Its README's "passes Google's conformance suite" claim
  (`README.md:10`) therefore means the **binary** suite only.
- Its conformance task (`conformance/mix/tasks/protox/task.ex`) likewise passes no
  `--maximum_edition`, against protoc v34.1 (`mix.lock`).

protox is well-engineered for what it covers (property + mutation testing, ~100% coverage) but
covers strictly less of the problem than elixir-protobuf. It does not change the options.

---

## Recommendation: the NIF premise survives, on correctness grounds

Yes — the "wrap buffa in a Rustler NIF" premise holds, but the map's framing should be
tightened, because the gap is narrower and more specific than "elixir-protobuf is unhealthy".

**What actually justifies the NIF:**

1. **Editions is a hard zero, with no path in flight.** Not partial, not in review, not filed.
   Closing it means writing feature resolution (defaults → file → message → field), plumbing
   six resolved features through the DSL, encoders, decoders, JSON, and textproto, replacing
   the `:proto2 | :proto3` atom throughout, implementing `DELIMITED` message encoding (groups,
   currently unimplemented), and adding editions test-message generation — which is itself
   blocked on adding `FEATURE_SUPPORTS_EDITIONS` to the plugin. That is a multi-month piece of
   work on a library with a bus factor of one, and no one has asked for it.
2. **The conformance bar is genuinely unmeasured on the editions axis.** buffa's claim of
   passing the full suite including editions is a strictly stronger, verified position than
   elixir-protobuf's "passes the suite with `maximum_edition` left at its proto3 default".
3. `buffa-descriptor`'s `DescriptorPool` + `DynamicMessage` sidesteps the codegen problem
   entirely: no Elixir-side plugin needs `FEATURE_SUPPORTS_EDITIONS`, because you feed it a
   `FileDescriptorSet` produced by plain `protoc --descriptor_set_out` (which has no plugin
   editions gate) at boot.

**What does NOT justify it — and should be struck from any argument:**

- "elixir-protobuf's JSON is weak." It is not. Canonical JSON is one exempted test away from
  clean, verified nightly against protobuf `main` (2863/2871 on the binary+JSON suite).
- "elixir-protobuf is abandoned." It is not — active release cadence, prompt security fix,
  ~9-day median merge, an ongoing conformance-hardening campaign.
- Performance. Unchanged: the map's zero-copy trap still applies.

**Two things this changes downstream:**

- **The message-representation ticket (#6) gets easier, not harder.** "Reuse elixir-protobuf's
  struct shape" is *more* attractive than the map assumed — the library is healthy and its
  struct/`__message_props__` conventions are stable and well tested. The reason to own the
  representation is editions semantics (explicit presence on scalars, which the `:maybe`
  return value in `Protobuf.Presence` shows the current struct cannot express), not library
  rot.
- **Add a falsification test before building.** The whole premise rests on §6. It is cheap to
  confirm from the other direction: run `mix conformance_test` in a checkout of
  elixir-protobuf with `--maximum_edition 2023` threaded into the runner args and see it fail
  to even dispatch. If that check ever comes back green, reopen this.

*Researched 2026-08-19 against `elixir-protobuf/protobuf@86b6d01`, `ahamez/protox@c792d70`,
and `protocolbuffers/protobuf@main`.*
