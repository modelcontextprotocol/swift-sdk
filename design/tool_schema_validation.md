# Tool schema validation

Issue [#233](https://github.com/modelcontextprotocol/swift-sdk/issues/233) adds opt-in JSON
Schema validation for tools registered with `addTool` (SEP-1613, SEP-2106). This note records
the decisions; the guide is [Schema validation](../docs/server.md#schema-validation).

## Bring your own engine

To support JSON Schema 2020-12 without adding an engine dependency, the SDK defines two
protocols, `JSONSchemaEngine` (compile once)
and `PreparedJSONSchema` (validate many times), and ships no engine. An application passes an
adapter as `schemaEngine` to `Server.init`. A first-party engine product, and validation by
default in 2.0, are follow-ups ([#525](https://github.com/modelcontextprotocol/swift-sdk/issues/525)). Until then SEP-1613 and SEP-2106 stay Partial in the ROADMAP.

`Server.Configuration` is `Codable`, so the engine is an initializer parameter like
`admissionCheck`, not a configuration field. It arrives through new initializer overloads, so
the released signatures stay (`api-breakage`).

## Where the checks run

Schemas are compiled when the tool is registered. Each call is checked off the server's actor
(`callValidated` is a `@concurrent` static function), before the handler for arguments and after
it for results. A task-backed call checks its result when the task's work finishes
(`HandlerContext.toolResultCheck` wraps the work in `runAsTask`). Raw
`setHandler(for: CallTool.self)` handlers bypass the registry and are not checked, unless they
delegate to `callRegisteredTool(_:context:)`, which checks.

## Failures

| Case | Result | Why |
|---|---|---|
| Arguments do not match `inputSchema` | Tool result, `isError: true`, up to five issues | SEP-1303: the model can correct the call |
| `structuredContent` does not match `outputSchema` | -32603, generic message; issue count and up to ten keyword locations in the log | A server fault (tools: servers MUST provide conforming results); a tool error invites retries, which is worst for non-idempotent tools |
| Input or output schema cannot be used | -32603 on every call, handler never runs; logged at registration; the tool stays in `tools/list` | SEP-2106: rejected rather than treated as permissive; no retry can fix it. Dropping the tool from the list would hide the fault and make the list depend on the engine |
| Engine's budget exceeded while validating arguments | Tool error naming the reason | Large arguments can cause it; smaller ones can pass |
| Any other engine error while validating arguments or results | -32603, the reason in the log | A schema or engine fault; a retry cannot fix it |

For output failures the log gets keyword locations only. They are positions in the tool's own
output schema. Instance locations are built from the result's keys and engine messages can
quote the result; either can hold user data, so neither is logged.

## The SDK's own check

Before an engine sees a schema, `SchemaPrecheck` refuses:

- nesting deeper than 64 levels, or more than 100,000 nodes;
- a `$ref` or `$dynamicRef` that resolves, against the nearest enclosing `$id`, to an `http`,
  `https`, `ftp`, `ws`, `wss` or `file` URI the schema does not declare with `$id`. The 2020-12
  meta-schemas pass: an engine resolves them from bundled copies.

Everything else unresolvable is the engine's to report as `.unresolvedReference` (option B in
the review of #233): the SDK does not reimplement 2020-12 base-URI resolution, which could drift
from the engine and reject valid schemas. The walk visits only schema positions, so a `"$ref"`
inside `const`, `enum`, `default`, `examples` or an unknown keyword is data. A JSON Pointer
reference makes its target a schema wherever it points, so the walk follows those too, and an
`http` reference hidden under `const` and reached by `"#/const"` is still refused. Older
dialects' `definitions`, `dependencies`, `additionalItems` and array-form `items` are walked for
engines that support them, but an `$id` below them, or below a pointer target, does not count as
declaring a URI: a 2020-12 engine sees no resource there and would fetch it. A network-path
reference (`//host/...`) without an absolute base (none, or only a relative `$id`) counts as a
network URI. Engine-defined reasons and messages are stripped of hidden characters and
limited by retained Unicode scalars before they reach a log or a tool error.

An empty reference names the current document (RFC 3986 section 4.4). Only the exact bundled
2020-12 document URIs receive the meta-schema exception. Scheme and host comparisons ignore
case, while paths retain their case. A scheme inferred for a network-path `$id` without an
absolute base serves only to check references below it. That subtree cannot declare resources.
The same restriction applies to an `$id` with surrounding whitespace or controls, or a
nonempty fragment. A trailing `#` alone is allowed. A network or file reference with
surrounding whitespace or controls cannot match a local or bundled resource.

Successful completed calls with an output schema require structured content. On object-only
revisions, omission is allowed only if the schema's top-level `type` explicitly excludes
objects. A supplied value must still be an object on those revisions, even if an array
would satisfy the schema. Direct calls without a protocol version keep the omission rule
and validate supplied values against the schema without a wire-format restriction.
The SDK leaves `$ref` and composition to the engine. A missing type alone gives no
evidence that objects are excluded.

## Engine contract

An engine treats a schema without `$schema` as 2020-12 and throws `.unsupportedDialect` for a
dialect it does not support; accepts boolean schemas and ignores unknown keywords; compares
numbers by value; never fetches a `$ref` or the meta-schema a `$schema` names; bounds its work; and should use ECMA-262 semantics for
`pattern`. The SDK cannot check bounded work or regex semantics; a non-conforming engine voids
them, while the SDK's own checks above still apply.

## Not in this change

- Client-side validation of `structuredContent` against cached `tools/list` schemas (a
  cursorless `tools/list` replaces the cache, later pages merge, `list_changed` drops it).
- Typed tools whose output is not an object: they return text only today. Emitting any JSON
  value as `structuredContent` at 2026-07-28 changes wire output without an engine, so it is
  a separate change.
