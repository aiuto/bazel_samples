# Overriding a BCR module with our own http_archive

How do you make every module in the build use *your* copy of a library,
when your copy is an `http_archive` with your own BUILD file and is not in
the BCR? This sample uses zlib, which is where we hit it in
[datadog-agent](https://github.com/DataDog/datadog-agent).

## The problem

- We have our own BUILD file for zlib, and an `http_archive` that applies
  it to the upstream source tarball.
- zlib is also in the BCR, but at a different version of the upstream
  source, and its BUILD file uses different flags than we want. So we do
  not use it.
- But other modules we build list zlib in their `MODULE.bazel` (protobuf,
  rules_java, pigz, libarchive, ...). Module resolution requires a
  `bazel_dep` for it, so the BCR zlib module comes into the build anyway.
- So we get two zlibs: `@zlib`, which is our
  `@@+http_archive+zlib`, and `@@zlib+`, the BCR module.

This has not hurt us yet, because the BCR copy ends up in tools (protoc and
friends), while our copy is in the code we ship. That is luck. We require
that our zlib, from the specific upstream URL, built with our specific
BUILD file, is the single source of truth, even though it is not in the BCR.

## Layout

Each variant is its own workspace, so they can be compared side by side.

| Directory | What it is |
| --- | --- |
| `some_tool/` | A module we use but do not own. It stands in for protobuf etc. It `bazel_dep`s on BCR `zlib@1.3.1.bcr.8`. |
| `problem/` | Our `http_archive` zlib plus `some_tool`. Two zlibs. |
| `shim/` | Fix 1: a `local_path_override` of `zlib` to a shim that aliases our zlib. |
| `archive_override/` | Fix 2: an `archive_override` that makes our zlib *be* the `zlib` module. |

Our `zlib.BUILD.bazel` defines `OUR_ZLIB_BUILD`, so a binary can say which
BUILD file it was compiled against. Run all three:

```
$ ./run_all.sh
== problem
//:app             zlib 1.3.2, built with our BUILD file
@some_tool//:tool  zlib 1.3.1, built with the BCR BUILD file
== shim
//:app             zlib 1.3.2, built with our BUILD file
@some_tool//:tool  zlib 1.3.2, built with our BUILD file
== archive_override
//:app             zlib 1.3.2, built with our BUILD file
@some_tool//:tool  zlib 1.3.2, built with our BUILD file
```

You can see the two zlibs in `problem/` directly:

```
$ cd problem
$ bazel cquery 'filter(zlib, kind(cc_library, deps(//:app) + deps(@some_tool//:tool)))'
@zlib//:zlib (2d89340)
@@zlib+//:z (2d89340)
```

`bazel mod explain zlib` shows who pulls in the BCR module. Note that it is
not only `some_tool`. `rules_cc` brings in `protobuf`, which wants zlib too,
so you can't avoid this problem by avoiding some dependency.

```
<root> (problem@_)
├───rules_cc@0.2.27
│   └───protobuf@33.4
│       ├───rules_java@9.1.0
│       │   └───zlib@1.3.1.bcr.8 #
│       └───zlib@1.3.1.bcr.8 #
└───some_tool@_
    └───zlib@1.3.1.bcr.8 #
```

## Fix 1: a shim module (what we did)

[DataDog/datadog-agent#62296](https://github.com/DataDog/datadog-agent/pull/62296)

Keep the `http_archive` as it is. Override the `zlib` module with a tiny
local module whose targets are aliases to our zlib:

```starlark
# shim/MODULE.bazel
local_path_override(
    module_name = "zlib",
    path = "bcr_shim",
)
```

```starlark
# shim/bcr_shim/BUILD.bazel
_ZLIB = "@@+http_archive+zlib//:zlib"

alias(name = "zlib", actual = _ZLIB, visibility = ["//visibility:public"])
alias(name = "z", actual = _ZLIB, visibility = ["//visibility:public"])
```

Now `bazel mod explain zlib` shows every dependent on `zlib@_`, and there
is one zlib in the build.

The cost: the shim has to name our repo by its **canonical** name,
`@@+http_archive+zlib`, because a non-root module cannot see the root
module's repos by apparent name. That breaks (loudly, with "no such
repository") if the `http_archive` is renamed, moved into a module
extension, or if Bazel changes its canonical naming scheme again. People,
and our AGENTS.md, complain about canonical-name references, with good reason.

## Fix 2: archive_override (strictly worse)

[DataDog/datadog-agent#62512](https://github.com/DataDog/datadog-agent/pull/62512)

Drop the `http_archive`. `bazel_dep` on `zlib` and `archive_override` it
with the upstream tarball, overlaying our BUILD file and a `MODULE.bazel`:

```starlark
# archive_override/MODULE.bazel
bazel_dep(name = "zlib", version = "1.3.2")
archive_override(
    module_name = "zlib",
    files = {
        "BUILD.bazel": "//:zlib.BUILD.bazel",
        "MODULE.bazel": "//:overlay.MODULE.bazel",
    },
    sha256 = "...",
    strip_prefix = "zlib-1.3.2",
    urls = ["https://github.com/madler/zlib/releases/download/v1.3.2/zlib-1.3.2.tar.gz"],
)
```

This gets rid of the shim, but it has a deal breaker.

Our BUILD file is now the BUILD file of a non-root module, so it sees only
the repos that *its* `MODULE.bazel` declares. Every direct dependency it
loads from has to be a `bazel_dep` in `overlay.MODULE.bazel`, so we have to
copy the version of each one from our top level `MODULE.bazel` into this
fake `MODULE.bazel`. In the agent that was `package_metadata`,
`platforms`, `rules_cc`, `rules_license` and `rules_pkg`
([the diff](https://github.com/DataDog/datadog-agent/pull/62512/changes#diff-b8fef5e366944715a94f7f1c3438046f2bcee733e84035c6ce377bf41e02e5c2)).

That is error prone. The copies are not just a declaration, they take part
in version resolution. When someone updates the root and forgets the
overlay, or bumps the overlay, the higher version wins for the whole
build. Bazel prints no warning. Try it here: set `rules_cc` to `0.2.30` in
`archive_override/overlay.MODULE.bazel` and leave the root at `0.2.27`:

```
$ bazel mod explain rules_cc
<root> (archive_override@_)
├───rules_cc@0.2.30 #
├───some_tool@_
│   └───rules_cc@0.2.30 #
└───zlib@_
    └───rules_cc@0.2.30 #
```

It doesn't get rid of canonical names either. Anything the BUILD file used
from the root module (in the agent, a repo of version constants) now needs
a canonical name, `@@+constants_repo+zlib_constants`, so we only moved them.

So it is strictly worse than the shim: same result, plus a second list of
versions to keep in sync by hand.

## What we actually want

Both fixes are workarounds for something `MODULE.bazel` cannot say. In
effect, we want:

```starlark
# in some_tool/MODULE.bazel (or any module we don't own)
bazel_dep(name = "zlib", version = FROM_PROJECT)
```

That is, a dependency that means "I need a zlib, and the root project
decides which one". The root then points `zlib` at whatever it uses: a BCR
module, an `http_archive` with its own BUILD file, a local directory. Major
version and `compatibility_level` would not matter, because the project
has made the decision.

The overrides we have today are close, but each one falls short:

- `single_version_override` can pin and patch a BCR module, but it is still
  the BCR source and the BCR BUILD file.
- `archive_override` / `git_override` / `local_path_override` replace the
  module, but the replacement has to *be* a module, with its own
  `MODULE.bazel` and its own view of repos. That is why both fixes above need
  canonical names or duplicate `bazel_dep`s.
- `override_repo` / `inject_repo` do let the root swap a repo by apparent
  name, but only for repos made by module extensions, not for `bazel_dep`
  modules.

What would fix this is an override that maps a module name to a repo the
root module already has, e.g.
`repo_override(module_name = "zlib", repo = "@zlib")`, handled in the
root's repo mapping, with no canonical names and no shim.
