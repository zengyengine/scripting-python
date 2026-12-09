# Python runtime

PocketPy 2.2.0 implements a Python subset and supplies `zengy` bridge functions and IDE stubs. No external CPython installation is required. The current runtime selects it for non-Lua entry scripts. It is not an installable official CLI package name. Use the Python learning path; arbitrary pip modules, complete ECS/physics access and CPython compatibility are not guaranteed.

See [official package documentation](../../../docs/packages/official/scripting-python.md) and [package usage](../../../docs/packages/using-packages.md).

## Generated API modules and stubs

From the SDK 0.4 development line the provider reads the SDK's language-neutral scripting API registry (`engine.script.api/1`). Every namespace registered by a package becomes an importable `zengy.<namespace>` module (enums, component proxies, functions, `on_<event>` subscriptions) without Python-specific code in that package. Values cross the boundary as copies: vectors as tuples, records as dicts, entities as ints.

The provider also supplies editor stubs through the SDK's generic typings hook, so `zengy script typings` writes `typings/zengy/*.pyi` for the whole composition. `src/stubs/` holds the static stubs for the hand-bound natives (`zengy.log`, `zengy.input`, `zengy.Key`); everything else is derived from the registry and is deterministic. Scripts may define `export_state()` and `import_state(schema, data)` to carry explicit state across a transactional reload.

Limits and trust model: see the SDK's generic scripting API documentation. Scripts are trusted game code; registry validation protects the engine from invalid calls but does not bound script CPU or memory.

## Migration status

This is a source snapshot from the engine migration branch, not an independent package release. Standalone dependency wiring and compatibility tests must be completed before publishing.
