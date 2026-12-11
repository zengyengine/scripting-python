# Python runtime

PocketPy implements a Python subset and exposes the supported Zengy bridge functions and IDE stubs. No external CPython installation is required. Select this optional provider explicitly in a managed project. Full CPython compatibility, pip modules and unrestricted SDK access are not guaranteed.

## Published release and installation

[v0.1.0](https://github.com/zengyengine/scripting-python/releases/tag/v0.1.0) is published for Zengy SDK v0.3.0; 0.2.0 targets SDK 0.4 (`engine = "^0.4.0"`) and is not yet published. From a compatible managed game:

```sh
zengy add scripting-python
```

Set `script_language` and `entry_script` in `game.toml` and run `zengy run`. Installing this provider does not expose every Zig API.

## Generated API modules and stubs

From the SDK 0.4 development line the provider reads the SDK's language-neutral scripting API registry (`engine.script.api/1`). Every namespace registered by a package becomes an importable `zengy.<namespace>` module (enums, component proxies, functions, `on_<event>` subscriptions) without Python-specific code in that package. Values cross the boundary as copies: vectors as tuples, records as dicts, entities as ints.

The provider also supplies editor stubs through the SDK's generic typings hook, so `zengy script typings` writes `typings/zengy/*.pyi` for the whole composition. `src/stubs/` holds the static stubs for the hand-bound natives (`zengy.log`, `zengy.input`, `zengy.Key`); everything else is derived from the registry and is deterministic. Scripts may define `export_state()` and `import_state(schema, data)` to carry explicit state across a transactional reload.

Limits and trust model: see the SDK's generic scripting API documentation. Scripts are trusted game code; registry validation protects the engine from invalid calls but does not bound script CPU or memory.

Managed projects generate provider composition; custom unmanaged applications wire their own dependencies. Consult the [official documentation](https://github.com/zengyengine/website/blob/main/content/docs/packages/official/scripting-python.md) and [package usage](https://github.com/zengyengine/website/blob/main/content/docs/packages/using-packages.md). Run the standalone tests against the SDK pin in `build.zig.zon`. Published tags remain immutable.
