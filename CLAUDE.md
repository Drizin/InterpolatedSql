# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Commands

All build/test commands run from `src/`.

```powershell
# Full clean + pack of all 4 NuGet packages (uses 'dotnet msbuild'; VS msbuild.exe only as fallback)
.\build.ps1                      # Release if src\Release.snk exists, else Debug
.\build.ps1 -configuration Debug # Debug also runs the self-contained tests
.\build.ps1 -RunTests            # also runs the suites that need live databases

# Day-to-day
dotnet build InterpolatedSql.Dapper.sln          # core + Dapper + both test projects
dotnet test InterpolatedSql.Tests\InterpolatedSql.Tests.csproj           # no database needed
dotnet test InterpolatedSql.Dapper.Tests\InterpolatedSql.Dapper.Tests.csproj  # needs live databases

# Single framework / single test
dotnet test InterpolatedSql.Tests\InterpolatedSql.Tests.csproj -f net8.0
dotnet test InterpolatedSql.Tests\InterpolatedSql.Tests.csproj -f net8.0 --filter "FullyQualifiedName~TestName"
dotnet test ... --filter "TestCategory=..."      # NUnit 3 + NUnit3TestAdapter
```

`src/publish.ps1` pushes `packages-local/*.nupkg` to nuget.org — it is untracked and carries a live API key; never commit it or echo its contents.

### Test databases

`InterpolatedSql.Tests` is pure in-memory assertion of generated SQL/parameters — always runnable, and the only suite `build.ps1` runs by default. `InterpolatedSql.Dapper.Tests` executes real queries against MSSQL (AdventureWorks2019), PostgreSQL (dvdrental) and MySQL, so `build.ps1` runs it only with `-RunTests`; connection strings come from `InterpolatedSql.Dapper.Tests/TestSettings.json` (tracked, so avoid committing local edits to it). Setup instructions live in `src/InterpolatedSql.Dapper.Tests/README.md`. When a change only affects SQL generation, prefer adding a test to `InterpolatedSql.Tests`.

## Projects

| Project | Notes |
|---|---|
| `InterpolatedSql` | Core, database/ORM-agnostic. The only place core logic lives. |
| `InterpolatedSql.StrongName` | **No sources of its own** — `<Compile Include="..\InterpolatedSql\**\*.cs" />` plus signing with `debug.snk`/`release.snk`. |
| `InterpolatedSql.Dapper` | Dapper integration (+ `.StrongName` twin, same glob trick). |
| `InterpolatedSql.EntityFrameworkCore7` | On disk but untracked and in **no solution**; not built by `build.ps1`. Treat as experimental. |
| `InterpolatedSql.ToStringRepro` | Untracked scratch repro project. |

Consequences: never add files to a `.StrongName` project (they are picked up automatically), and when bumping `<Version>` bump it in all four packable csproj files.

`<LangVersion>9.0</LangVersion>` for the shipped libraries (no file-scoped namespaces, no raw string literals, no `global using`) — test projects use 10/11. `<Nullable>enable</Nullable>` everywhere. `DocumentationFile` is set, so every public member needs an XML doc comment.

## Target frameworks and the build scripts

Packages build `netstandard2.0;net472;net8.0;net10.0;net11.0`; test projects build `net472;net8.0;net10.0;net11.0`. Dropped: net5.0, net6.0, net7.0, net9.0, and **net462, whose support ends 12 January 2027** (4.7.2 is the oldest .NET Framework release still supported).

Two lists in `src/build-common.ps1` are the single source of truth — update them as releases ship or reach end-of-life:

- **`$script:ActiveDotnetReleases = @(10, 11)`** — in support. Release builds *must* cover these and throw if a runtime is missing; tests run on them.
- **`$script:CompatibilityDotnetReleases = @(8)`** — out of support but still packed, so net8 consumers keep the `InterpolatedStringHandler` path instead of silently falling back to the regex-parsing netstandard2.0 leg. net8.0 is here because Dapper — this library's own dependency — plus Serilog, Polly, Autofac and NUnit all still ship a net8.0 leg.

  Packages only need a *targeting pack* (restored from NuGet) to build a compatibility leg, so Release never fails over one. Test projects must **run** what they build, so their list is computed with `-RequireRuntimeForCompatibility`: a machine without the net8.0 runtime tests one leg fewer instead of failing.

That fallback is not academic: in the built package, `lib/netstandard2.0` and `lib/net472` are ~54 KB while `lib/net8.0`, `lib/net10.0` and `lib/net11.0` are ~62 KB — the difference is the ~59 `#if NET6_0_OR_GREATER` regions, including the whole `InterpolatedSqlHandler` type. Dropping a modern leg doesn't break consumers (netstandard2.0 covers net461+), it silently downgrades them to regex parsing.

- **`src/build-common.ps1`** defines functions only — dot-sourcing it must stay side-effect free. `Get-BuildEnvironment` probes SDKs, runtimes and .NET Framework reference assemblies once; `Get-TargetFrameworks` derives the list from that plus the configuration.
- **Release forces every active release and throws** if a runtime (or the net472 targeting pack) is missing, so a release can never silently cover less than it should. **Debug is best-effort**: newest installed runtime only, never throws.
- **`dotnet msbuild` is the build engine.** Every project here is SDK-style; Visual Studio's `msbuild.exe` is only a fallback for machines with no `dotnet` on PATH (`Invoke-MSBuildProject -Engine Auto`, the default). Pass `-Engine VisualStudio` only if a future non-SDK project needs it.
- **The framework list reaches MSBuild as an environment property**, never `/p:TargetFrameworks=...` — a `;`-separated value can't be quoted portably across `msbuild.exe`, the `dotnet` muxer, and the two PowerShell versions. That's why every csproj declares `<TargetFrameworks Condition="'$(TargetFrameworks)' == ''">`: the script's value wins when set, and the csproj default applies in the IDE. Restore, build and test must all be passed the same list or the build fails with NETSDK1005.
- Write `net10.0`, never `net10` — NuGet reads a bare two-digit moniker as .NETFramework 1.0 and restore fails with NU1202.
- **`src/Directory.Build.props`** applies to every project under `src/`, including the two StrongName projects that are in no solution. It currently only sets `<NoWarn>$(NoWarn);CS1573;CS1591</NoWarn>` — the two XML-documentation warnings, which together were 752 of the 774 warnings in a full Release build. `DocumentationFile` stays set, so the XML docs that exist are still generated and shipped. Note that a csproj setting its own `<NoWarn>` would override rather than extend this.

## Architecture

### The core pipeline

A builder never concatenates values into SQL. It keeps two things side by side:

- `_format` (a `StringBuilder`) holding composite-format text — `"SELECT * FROM Product WHERE Id={0}"`, with literal curly braces escaped.
- `_sqlParameters` (`List<InterpolatedSqlParameter>`) holding the interpolated arguments, plus `_explicitParameters` for named parameters added via `AddParameter()`.

`Sql` is rendered lazily by `BuildSql(format, sqlParameters)`, which `string.Format`s the placeholders with names produced by `CalculateAutoParameterName` + `FormatParameterName` (`@p0`, `@p1`, … configurable for Oracle etc.). `InterpolatedSqlBuilderBase` (`SqlBuilders/InterpolatedSqlBuilderBase.cs`, ~850 lines) owns all of this and is the most important file in the repo.

There are **two parsing paths that must both keep working**:

1. **.NET 6+**: `InterpolatedSqlHandler` / `InterpolatedSqlHandler<B>` (`[InterpolatedStringHandler]` ref structs) receive literals and arguments directly from the compiler — no regex.
2. **Older TFMs / explicit `FormattableString` overloads**: `InterpolatedSqlParser` re-parses `FormattableString.Format` with a regex to recover placeholder position, alignment and format specifier.

Both funnel into the same `AppendLiteral` / `AppendArgument` methods. Anything behind `#if NET6_0_OR_GREATER` has a non-handler counterpart that needs the equivalent change. F#-style callers also rely on the plain `FormattableString` overloads existing alongside the handler ones.

### Format specifiers are semantics, not formatting

What follows the colon in `{value:xxx}` is extracted into `InterpolatedSqlParameter.Format` and interpreted by `InterpolatedSqlParser.TransformArgument`:

- `:raw` — interpolate the value straight into the SQL text (dynamic column/table names); caller is responsible for sanitizing.
- `varchar(50)`, `nvarchar(MAX)`, `char(n)`, `text`, … — wrapped into `StringParameterInfo` (`IsAnsi` / `IsFixedLength` / `Length`), which the Dapper layer converts to `DbString`.
- Direction/`DbType` hints produce `DbTypeParameterInfo`.

Any specifier that survives unrecognized to `SqlParameterMapper.GetParametersDictionary` throws `ArgumentException`. Adding a new specifier means touching `TransformArgument` **and** the handler path.

### Builders and generics

See `Advanced.md` for the full explanation. Conventions:

- `U` — the concrete builder type (Fluent Builder with Recursive Generics, so inherited fluent methods return the subclass).
- `R` — what `Build()` returns (`IInterpolatedSql`, or `IDapperSqlCommand` for Dapper).
- `RB` — for "enriching" builders, the intermediate builder type that produces `R`.

Hierarchy: `InterpolatedSqlBuilderBase` → `InterpolatedSqlBuilderBase<U,R>` → `SqlBuilder<U,R>` → `QueryBuilder<U,RB,R>` / `FluentQueryBuilder` / `InsertUpdateBuilder<U,RB,R>`, with non-generic façades (`SqlBuilder`, `QueryBuilder`) for ordinary use.

Two interfaces drive the output: `IBuildable<R>.Build()` produces the immutable result (`ImmutableInterpolatedSql` / `ImmutableDapperCommand`), and `ISqlEnricher.GetEnrichedSql()` lets a builder rewrite the statement it accumulated. `QueryBuilder` uses the latter to splice its `Filters` collection into the `/**where**/` (or `{where}`) placeholder — `/**filters**/` injects `AND <filters>` without the `WHERE` keyword, and if no placeholder is present the `WHERE` block is appended.

### Options

`InterpolatedSqlBuilderOptions` is both per-builder and global: builders default to `InterpolatedSqlBuilderOptions.Create()`, which **copies every property individually** from the mutable static `DefaultOptions`. Adding an option means adding it to the property list *and* to `Create()`, or it silently won't inherit the global default. Notable behaviors configured here: auto-spacing between appended blocks, stripping single quotes accidentally wrapped around arguments, `ReuseIdenticalParameters`, `AutoAdjustMultilineString`, and the parameter naming/symbol functions.

### Dapper layer

`InterpolatedSql.Dapper` mirrors the core folder structure (`SqlBuilders/SqlBuilder`, `QueryBuilder`, `FluentQueryBuilder`, `InsertUpdateBuilder`) with subclasses whose `R` is `IDapperSqlCommand` (an `IInterpolatedSql` that also carries the `IDbConnection`). `Build()`/`ToDapperSqlCommand()` runs the parameters through `SqlParameterMapper` to produce Dapper `DynamicParameters` (commands always use `DynamicParameters`, not the raw `ParametersDictionary`). Override `SqlParameterMapper.DefaultMapper` to change parameter mapping.

Execution lives entirely in extension methods — `IDapperSqlBuilderExtensions` (builder → `Query`/`Execute`/`QueryMultiple`/… sync+async) and `IDapperSqlCommandExtensions`. `IDbConnectionExtensions` provides the entry points (`connection.SqlBuilder($"…")`, `.QueryBuilder($"…")`, `.FluentQueryBuilder()`).

`SqlBuilderFactory` (both core and Dapper) instantiates builders **by reflection on exact constructor signatures** — `(IDbConnection)`, `(IDbConnection, FormattableString)`, `(IDbConnection, int, int)`, each with an optional trailing `InterpolatedSqlBuilderOptions`. A custom builder that omits one of these throws `MissingMemberException` at runtime, not compile time.

## Docs

`README.md` (overview), `Builders.md` (per-builder usage and string features), `Advanced.md` (generics/extensibility design), `FAQ.md`. Each package also ships `NuGetReadMe.md`. Behavior changes that are user-visible generally belong in `Builders.md`.
