# Environment preparation. Each context gets a scratch project and manifest under the report
# directory, combining the projects the context names. The analyzed projects, manifests and
# preferences are never written, and package sources stay in place, so diagnostics name the
# original files. Preparation runs in its own process; see `scripts/prepare.jl`.

"Write `data` to `path` as TOML, whole or not at all, since other processes read results."
function _write_toml(path::String, data)
    mkpath(dirname(path))
    partial = path * ".partial"
    open(io -> TOML.print(io, data; sorted=true), partial, "w")
    mv(partial, path; force=true)
    return path
end

"A prepared scratch environment, or the reason it could not be prepared."
struct Environment
    status::Symbol
    dir::String
    message::String
end

ready(environment::Environment) = environment.status === :ready

function _project_file(path::String)
    isempty(path) && return nothing
    isfile(path) && return abspath(path)
    return Pkg.Types.projectfile_path(abspath(path); strict=true)
end

"The projects whose dependencies a context combines, the owning package first."
_context_envs(context::Context) = [Pkg.Types.EnvCache(file) for file in _context_files(context)]

"Names code can load in a context's environment: its projects, their dependencies and triggers."
function _loadable(context::Context)
    names = Set{String}(keys(context.triggers))
    for file in _context_files(context)
        raw = TOML.parsefile(file)
        haskey(raw, "name") && push!(names, raw["name"])
        union!(names, keys(get(raw, "deps", Dict())))
        context.test && union!(names, get(get(raw, "targets", Dict()), "test", String[]))
    end
    return names
end

"The UUID of the package a registry names `name`, if exactly one."
function _registered(name::String)
    uuids = unique!([uuid for registry in Pkg.Registry.reachable_registries()
                     for uuid in Pkg.Registry.uuids_from_name(registry, name)])
    return length(uuids) == 1 ? only(uuids) : nothing
end

"""
A note on the package `name` from the registry if it resolves to `version`, older than its
`newest` release, or with `installed` its newest installed one, by a breaking one, as the
compat bounds or locked versions of an environment can hold it back. It then may not load, or
not as the code expects.
"""
function _held_back(name::String, version, newest; installed::Bool=false)
    version isa VersionNumber && newest isa VersionNumber && version < newest &&
        !(newest in Pkg.Types.semver_spec(string(version))) || return nothing
    return "$name resolves to $version, below its newest $(installed ? "installed " : "")release, $newest: " *
           "the compat bounds or locked versions of this environment hold it back."
end

"""
The newest release the registries have of the package `uuid`, if any; with `installed`, of
those installed, which alone resolution offline considers.
"""
function _newest(uuid::UUID; installed::Bool=false)
    versions = VersionNumber[]
    for registry in Pkg.Registry.reachable_registries()
        entry = get(registry, uuid, nothing)
        entry === nothing && continue
        info = Pkg.Registry.registry_info(registry, entry)
        append!(versions, (version for (version, release) in info.version_info if !release.yanked &&
            (!installed || ispath(Pkg.Operations.find_installed(entry.name, uuid, release.git_tree_sha1)))))
    end
    return isempty(versions) ? nothing : maximum(versions)
end

function _context_files(context::Context)
    files = String[]
    owner = _project_file(context.owner)
    owner === nothing || push!(files, owner)
    selected = _project_file(context.project)
    isempty(context.project) || selected !== nothing || error("no Julia project at $(context.project)")
    selected === nothing || push!(files, selected)
    if context.test && owner !== nothing
        tests = _project_file(joinpath(dirname(owner), "test"))
        tests === nothing || push!(files, tests)
    end
    return unique!(files)
end

function _merge_dep!(deps::Dict{String,String}, name::String, uuid)
    uuid = string(uuid)
    get(deps, name, uuid) == uuid || error("conflicting UUIDs for $name: $(deps[name]) and $uuid")
    deps[name] = uuid
    return deps
end

_bound(bound::Pkg.Versions.VersionBound) = bound.n == 0 ? "0" : join(bound.t[1:bound.n], ".")
"A version range in compat syntax: Pkg prints ranges in a notation compat reads differently."
_compat(range::Pkg.Versions.VersionRange) = range.upper.n == 0 ? ">= " * _bound(range.lower) : _bound(range.lower) * " - " * _bound(range.upper)

function _merge_compat!(compat::Dict{String,String}, name::String, value::String)
    if haskey(compat, name)
        both = intersect(Pkg.Types.semver_spec(compat[name]), Pkg.Types.semver_spec(value))
        isempty(both) && error("incompatible compat bounds for $name: $(compat[name]) and $value")
        compat[name] = join(_compat.(both.ranges), ", ")
    else
        compat[name] = value
    end
    return compat
end

"Pkg metadata permits missing names and UUIDs; validate them once, at this boundary."
function _identity(package, description::String)
    package === nothing && error("$description has no name or UUID")
    name, uuid = package.name, package.uuid
    name isa String || error("$description has no name")
    uuid isa UUID || error("$description ($name) has no UUID")
    return (; name, uuid)
end

"A `[sources]` declaration with paths made absolute relative to its project."
function _source(declaration, directory::String)
    source = Dict{String,String}(string(k) => string(v) for (k, v) in declaration)
    if haskey(source, "path")
        source["path"] = _absolute(directory, source["path"])
    elseif haskey(source, "url") && !occursin(r"^[a-zA-Z][a-zA-Z0-9+.-]*://|^[^/@:]+@[^/:]+:", source["url"])
        source["url"] = abspath(directory, source["url"])   # a local Git repository
    end
    return source
end

"The scratch Project.toml for a context, and the effective preferences of its projects."
function _scratch_project(context::Context, envs)
    deps, bindings, compat = Dict{String,String}(), Dict{String,String}(), Dict{String,String}()
    sources = Dict{String,Dict{String,String}}()
    workspace = Set{String}()
    preferences = Dict{String,Any}()
    # Julia's own merge implements workspace inheritance, `__clear__` and the precedence
    # of JuliaLocalPreferences.toml over LocalPreferences.toml.
    for file in unique!(reduce(vcat, (reverse(Base.get_projects_workspace_to_root(env.project_file)) for env in envs);
                               init=String[]))
        preferences = Base.recursive_prefs_merge(preferences, Base.collect_preferences(file, nothing))
    end
    for env in envs
        raw = TOML.parsefile(env.project_file)
        directory = dirname(env.project_file)
        foreach(((name, uuid),) -> _merge_dep!(deps, name, uuid), get(raw, "deps", Dict()))
        for section in ("extras", "weakdeps"), (name, uuid) in get(raw, section, Dict())
            _merge_dep!(bindings, name, uuid)
        end
        if context.test
            # Pkg has already rejected test targets that name undeclared packages.
            for name in get(get(raw, "targets", Dict()), "test", String[])
                uuid = get(get(raw, "extras", Dict()), name, get(get(raw, "weakdeps", Dict()), name, get(deps, name, nothing)))
                uuid === nothing || _merge_dep!(deps, name, uuid)
            end
        end
        pkg = env.pkg
        if pkg !== nothing
            package = _identity(pkg, "package at $directory")
            _merge_dep!(deps, package.name, package.uuid)
            sources[package.name] = Dict("path" => directory)
        end
        for (name, declaration) in get(raw, "sources", Dict())
            source = _source(declaration, directory)
            get(sources, name, source) == source || error("conflicting [sources] for $name")
            sources[name] = source
        end
        foreach(((name, value),) -> _merge_compat!(compat, name, value), get(raw, "compat", Dict()))
        union!(workspace, dirname.(keys(env.workspace)))
    end
    foreach(((name, uuid),) -> _merge_dep!(deps, name, uuid), context.triggers)
    for (name, directory) in context.imports
        haskey(deps, name) && continue
        if isempty(directory)
            uuid = _registered(name)
            uuid === nothing || _merge_dep!(deps, name, uuid)
        else
            file = _project_file(directory)
            file === nothing && error("no Julia project at $directory")
            _merge_dep!(deps, name, _identity(Pkg.Types.EnvCache(file).pkg, "package at $directory").uuid)
            sources[name] = Dict("path" => directory)
        end
    end
    filter!(((name, _),) -> haskey(deps, name), sources)
    filter!(((name, _),) -> name == "julia" || haskey(deps, name), compat)
    # Preferences may name packages through [extras]/[weakdeps]; keep those bindings
    # without promoting the packages to dependencies.
    filter!(((name, _),) -> !haskey(deps, name), bindings)
    project = Dict{String,Any}("deps" => deps)
    isempty(bindings) || (project["extras"] = bindings)
    isempty(compat) || (project["compat"] = compat)
    isempty(sources) || (project["sources"] = sources)
    # Pkg retains native workspace constraints and member identities this way.
    isempty(workspace) || (project["workspace"] = Dict("projects" => sort!(collect(workspace))))
    return project, preferences
end

function _absolute!(entry::Pkg.Types.PackageEntry, manifest_file::String)
    directory = dirname(manifest_file)
    path = entry.path
    path === nothing || (entry.path = abspath(directory, path))
    source = entry.repo.source
    source === nothing || Pkg.Types.isurl(source) || (entry.repo.source = abspath(directory, source))
    return entry
end

"The existing manifests of a context's projects, merged, as the resolution seed."
function _seed_manifest(envs)
    manifest = Pkg.Types.Manifest()
    manifest.manifest_format = v"2.0"
    manifest.julia_version = VERSION
    for env in envs
        merge!(manifest.registries, deepcopy(env.manifest.registries))
        for (uuid, entry) in env.manifest
            haskey(manifest, uuid) || (manifest[uuid] = _absolute!(deepcopy(entry), env.manifest_file))
        end
    end
    return manifest
end

function _local_entry(file::String)
    project = Pkg.Types.read_project(file)
    package = _identity(project, "path dependency at $(dirname(file))")
    version = something(project.version, v"0.0.0")
    entry = Pkg.Types.PackageEntry(; package.name, package.uuid, version, path=dirname(file),
        project.entryfile, deps=copy(project.deps), weakdeps=copy(project.weakdeps), exts=copy(project.exts))
    return (; package..., deps=project.deps, sources=project.sources), entry
end

"""
Point every path dependency at its declared location and refresh its metadata from its
current Project.toml, since a manifest's copy of it can be stale. Entries nothing reaches
any more are dropped, so an obsolete developed checkout cannot fail preparation.
"""
function _refresh_paths!(manifest, project::Dict, envs)
    declared = Dict{UUID,Dict{String,String}}()
    explicit = Set{UUID}()
    pending = Tuple{String,UUID}[(name, UUID(uuid)) for (name, uuid) in project["deps"]]
    for (name, source) in get(project, "sources", Dict())
        uuid = UUID(project["deps"][name])
        declared[uuid] = source
        push!(explicit, uuid)
    end
    function declare!(uuid, source, name)
        get(declared, uuid, source) == source || error("conflicting sources for $name ($uuid)")
        declared[uuid] = source
    end
    edges(deps) = ((name, uuid) for (name, uuid) in deps)
    for env in envs, (file, member) in env.workspace
        append!(pending, edges(member.deps))
        if member.uuid !== nothing && member.name !== nothing
            declare!(member.uuid, Dict("path" => dirname(file)), member.name)
            push!(explicit, member.uuid)
            push!(pending, (member.name, member.uuid))
        end
        for (name, source) in member.sources
            haskey(member.deps, name) || continue
            declare!(member.deps[name], _source(source, dirname(file)), name)
            push!(explicit, member.deps[name])
        end
    end
    seen = Set{UUID}()
    while !isempty(pending)
        name, uuid = popfirst!(pending)
        uuid in seen && continue
        push!(seen, uuid)
        old = get(manifest, uuid, nothing)
        source = get(declared, uuid, nothing)
        path = source === nothing ? (old === nothing ? nothing : old.path) : get(source, "path", nothing)
        if path === nothing
            if old === nothing && Pkg.Types.is_stdlib(uuid)
                file = _project_file(Pkg.Types.stdlib_path(name))
                if file !== nothing
                    _, entry = _local_entry(file)
                    entry.path = nothing
                    manifest[uuid] = old = entry
                end
            elseif source !== nothing && haskey(source, "url") && old !== nothing && old.path !== nothing
                # An explicit URL replaces a stale developed checkout; resolution fills it in.
                delete!(manifest.deps, uuid)
                old = nothing
            end
            old === nothing || append!(pending, edges(old.deps))
            continue
        end
        file = _project_file(abspath(path))
        file === nothing && error("path dependency $name ($uuid) is missing at $path")
        package, entry = _local_entry(file)
        package.uuid == uuid || error("UUID mismatch for $name at $path: expected $uuid, found $(package.uuid)")
        package.name == name || error("package name mismatch at $path: expected $name, found $(package.name)")
        manifest[uuid] = entry
        for (child, child_source) in package.sources
            haskey(package.deps, child) && !(package.deps[child] in explicit) &&
                declare!(package.deps[child], _source(child_source, dirname(file)), child)
        end
        append!(pending, edges(package.deps))
    end
    filter!(((uuid, _),) -> uuid in seen, manifest.deps)
    return manifest
end

function _unavailable(env)
    missing = String[]
    for (name, uuid) in env.project.deps
        Pkg.Types.is_stdlib(uuid) || haskey(env.manifest, uuid) || push!(missing, "$name ($uuid)")
    end
    for entry in values(env.manifest), (name, uuid) in entry.deps
        Pkg.Types.is_stdlib(uuid) || haskey(env.manifest, uuid) || push!(missing, "$name ($uuid), needed by $(entry.name)")
    end
    isempty(missing) || return "unresolved dependencies: " * join(sort!(unique!(missing)), "; ")
    absent = [package.name for package in Pkg.Operations.load_all_deps(env)
              if !Pkg.Operations.is_package_downloaded(env.manifest_file, package)]
    isempty(absent) || return "packages not installed: " * join(sort!(absent), ", ")
    Pkg.Operations.is_instantiated(env, true) || return "package artifacts are not installed"
    return ""
end

# Git clones
# ==========
# Pkg clones a package's repository into the depot's `clones` directory the first time it
# needs it, and fetches into that clone later, without a lock. Preparations run side by side,
# each in its own process, so they would clone into the same directory at once: one finds the
# other's clone half made, with Git's placeholder HEAD `refs/heads/.invalid`, and fails, or
# deletes it. Preparation processes therefore lock each clone while Pkg works in it (see
# `lock_clones!`).

"The lock files of the depot clones this process holds, by clone."
const _CLONE_LOCKS = Dict{String,IOStream}()

"The clones that the Pkg call this task is in has locked, which it unlocks when it returns."
const _CLONE_SCOPE = Base.ScopedValues.ScopedValue{Union{Nothing,Vector{String}}}(nothing)

const _LOCK_EX_NB = Cint(2 | 4)   # flock(2)'s LOCK_EX | LOCK_NB, on Linux and macOS alike

"""
Take the lock on the clone `target`: an `flock` on `target.lock`, which needs no refreshing
however long its holder blocks, and which the kernel releases when the holder dies. This
process polls for it, so that it keeps refreshing Pkg's own locks while it waits. A holder
removes the file before it unlocks it, so a lock taken on a file that is no longer there
is none, and is taken again.
"""
function _lock_clone(target::String)
    file = target * ".lock"
    while true
        stream = open(file, "w")
        result = ccall(:flock, Cint, (Cint, Cint), fd(stream), _LOCK_EX_NB)
        errno = Libc.errno()
        if result == 0
            status, locked = stat(file), stat(stream)
            if (status.device, status.inode) == (locked.device, locked.inode)
                _CLONE_LOCKS[target] = stream
                return nothing
            end
        elseif errno != Libc.EAGAIN && errno != Libc.EINTR
            close(stream)
            systemerror("locking $file", errno)
        end
        close(stream)
        result == 0 || sleep(0.5)
    end
end

function _unlock_clone(target::String)
    stream = pop!(_CLONE_LOCKS, target)
    rm(target * ".lock"; force=true)
    close(stream)   # which unlocks it
    return nothing
end

"""
Whether `path` holds a clone Pkg can use. A clone that was stopped before it ended is not a
repository yet, has no references, which Git writes once it has the objects, or has Git's
placeholder HEAD. A clone whose HEAD names a branch its remote lacks is complete.
"""
function _valid_clone(path::String)
    try
        return LibGit2.with(LibGit2.GitRepo(path)) do repo
            !isempty(LibGit2.ref_list(repo)) &&
                LibGit2.with(LibGit2.fullname, LibGit2.GitReference(repo, "HEAD")) != "refs/heads/.invalid"
        end
    catch err
        err isa LibGit2.GitError || rethrow()
        return false
    end
end

"""
Open the clone at `target`, which this process has locked, or make it: a broken clone, which
a process that is not a JETSweep preparation can leave, is made again. A clone is made in
`target.partial` and moved into place once complete, so `target` is never half made, and
Pkg's cleanup of a clone that fails removes only that directory; one that a killed
preparation left there is removed first.
"""
function _open_clone(io::IO, target::String, url; kwargs...)
    partial = target * ".partial"
    rm(partial; recursive=true, force=true)
    ispath(target) && !_valid_clone(target) && rm(target; recursive=true, force=true)
    ispath(target) && return LibGit2.GitRepo(target)
    LibGit2.close(Pkg.GitTools.clone(io, url, partial; kwargs...))
    mv(partial, target)
    return LibGit2.GitRepo(target)
end

"""
Pkg's `ensure_clone`, which opens a clone or makes it, with a clone of a depot's `clones`
directory locked against other processes: by the Pkg call this task is in until it returns
(see `lock_clones!`), or else while it is opened or made. Clones elsewhere, as `Pkg.develop`
makes, are not locked.
"""
function _ensure_clone(io::IO, target_path, url; kwargs...)
    target = String(target_path)
    if !any(depot -> dirname(abspath(target)) == abspath(depot, "clones"), DEPOT_PATH)
        return ispath(target) ? LibGit2.GitRepo(target) : Pkg.GitTools.clone(io, url, target; kwargs...)
    end
    scope = _CLONE_SCOPE[]
    locks = !haskey(_CLONE_LOCKS, target)
    if locks
        mkpath(dirname(target))
        _lock_clone(target)
        scope === nothing || push!(scope, target)
    end
    try
        return _open_clone(io, target, url; kwargs...)
    finally
        locks && scope === nothing && _unlock_clone(target)
    end
end

"Run `f`, a Pkg call, unlocking the clones it locks when it returns."
function _with_clones(f)
    scope = String[]
    try
        return Base.ScopedValues.with(f, _CLONE_SCOPE => scope)
    finally
        foreach(_unlock_clone, scope)
    end
end

const _CLONES_LOCKED = Ref(false)

"""
Make Pkg lock its Git clones in this process, as JETSweep's preparation processes do (see
`_ensure_clone`). The Pkg calls that preparation makes and that use a clone, which install
a package from its repository, hold its lock until they return: one clone at a time, and
never while they wait for another lock, such as Pkg's lock on a package it installs, so
that preparations cannot wait for each other in a cycle. Other Pkg calls hold a clone's
lock while it is opened or made. Pkg's own processes, and those preparing environments with
`prepare` directly, take none of these locks, nor do processes on systems without `flock`.
"""
function lock_clones!()
    (_CLONES_LOCKED[] || !Sys.isunix()) && return nothing
    Core.eval(Pkg.GitTools, :(ensure_clone(io::IO, target_path, url; kwargs...) =
                                  $_ensure_clone(io, target_path, url; kwargs...)))
    # Each replaces the method with one of its signature that calls the original.
    for f in (Pkg.Operations.install_git, Pkg.Types.handle_repo_add!)
        method = only(methods(f))
        arguments = [Symbol(:argument, i) for i in 2:length(method.sig.parameters)]
        signature = [:($name::$type) for (name, type) in zip(arguments, method.sig.parameters[2:end])]
        Core.eval(method.module, :($(method.name)($(signature...)) =
                                       $_with_clones(() -> $invoke($f, $method, $(arguments...)))))
    end
    _CLONES_LOCKED[] = true
    return nothing
end

"Resolve workspace bounds by UUID when the analyzer has a private package of the same name."
function _resolve_workspace_versions!(ctx, packages)
    hidden = Tuple{Pkg.Types.Project,String,Pkg.Types.Compat}[]
    bounds = Dict{UUID,Pkg.Types.VersionSpec}()
    try
        # Pkg intersects workspace compat by name, including anonymous test projects.
        # Keep each member's constraint on its own dependency, without constraining a
        # private namesake such as JETLS's JET. Restore the members before Pkg records
        # the manifest hash; the original workspace files are never written.
        for project in values(ctx.env.workspace), (name, compat) in collect(project.compat)
            name == "julia" && continue
            uuid = get(project.deps, name, get(project.weakdeps, name, get(project.extras, name, nothing)))
            uuid === nothing && continue
            any(entry -> entry.name == name && entry.uuid != uuid, values(ctx.env.manifest)) || continue
            push!(hidden, (project, name, pop!(project.compat, name)))
            bounds[uuid] = intersect(get(bounds, uuid, Pkg.Types.VersionSpec()), compat.val)
        end
        for package in packages
            bound = get(bounds, package.uuid, nothing)
            bound === nothing && continue
            allowed = intersect(package.version, bound)
            isempty(allowed) && throw(Pkg.Resolve.ResolverError(
                "$(package.name)@$(package.version) does not satisfy its workspace compatibility $bound"))
            package.version isa VersionNumber || (package.version = allowed)
        end
        dependencies = Pkg.Operations.resolve_versions!(ctx.env, ctx.registries, packages, ctx.julia_version, false)
        # Resolution can add transitive packages and refresh fixed versions from their
        # sources. Check those final versions too, including workspace weak dependencies.
        for package in packages
            bound = get(bounds, package.uuid, nothing)
            bound === nothing && continue
            package.version in bound || throw(Pkg.Resolve.ResolverError(
                "$(package.name)@$(package.version) does not satisfy its workspace compatibility $bound"))
        end
        return dependencies
    finally
        for (project, name, compat) in hidden
            project.compat[name] = compat
        end
    end
end

"""
Resolve and download with Pkg's own stages, stopping before the build step that
`Pkg.resolve` would run. `exact` keeps the seed manifest's versions.
"""
function _resolve!(ctx::Pkg.Types.Context; exact::Bool, download::Bool)
    ops = Pkg.Operations
    ops.prune_manifest(ctx.env)
    packages = Pkg.Types.PackageSpec[]
    Pkg.API.append_all_pkgs!(packages, ctx, exact ? Pkg.PKGMODE_MANIFEST : Pkg.PKGMODE_PROJECT; workspace=true)
    for package in packages
        identity = _identity(package, "dependency")
        # Pkg looks `[sources]` up by name. They must not reach a private namesake, such as
        # the analyzer's vendored JET when the target develops its own JET.
        if get(ctx.env.project.deps, identity.name, nothing) == identity.uuid
            Pkg.API.update_source_if_set(ctx.env, package)
            path, repo = Pkg.Types.get_path_repo(ctx.env.project, ctx.env.project_file, ctx.env.manifest_file, identity.name)
        else
            package.path, package.repo = nothing, Pkg.Types.GitRepo()
            path, repo = nothing, Pkg.Types.GitRepo()
        end
        ops.up_load_versions!(ctx, package, get(ctx.env.manifest, identity.uuid, nothing), path, repo,
                              exact ? Pkg.UPLEVEL_FIXED : Pkg.UPLEVEL_MAJOR)
    end
    for package in packages
        ops.up_load_manifest_info!(package, get(ctx.env.manifest, package.uuid, nothing))
    end
    packages = ops.load_direct_deps(ctx.env, packages; preserve=exact ? Pkg.PRESERVE_NONE : Pkg.PRESERVE_DIRECT)
    ops.check_registered(ctx.registries, packages)
    dependencies = _resolve_workspace_versions!(ctx, packages)
    ops.update_manifest!(ctx.env, packages, dependencies, ctx.julia_version, ctx.registries)
    download && ops.download_source(ctx)
    ops.fixups_from_projectfile!(ctx)
    download && ops.download_artifacts(ctx; julia_version=ctx.julia_version)
    _supply_revise!(ctx.env.manifest)
    Pkg.Types.write_env(ctx.env; update_undo=false)
    return nothing
end

const _JETLS = UUID("a3b70258-0602-4ee2-b5a6-54c2470400db")
const _JETLSCORE = UUID("8d6afe4c-923b-5912-b63d-b990009c9e74")
const _TESTRUNNER = UUID("65a77010-ae58-5cc9-8243-71cff1cf0f92")

"""
Make Revise a dependency of JETLSCore, which loads it for its Revise-based package analysis
(`JETLS_DEV_MODE`): the Revise JETLS vendors, which JET loads too. JETLS releases leave Revise
out of JETLSCore's dependencies, since they never enable that mode themselves, so JETSweep
supplies it.
"""
function _supply_revise!(manifest)
    core, jetls = get(manifest, _JETLSCORE, nothing), get(manifest, _JETLS, nothing)
    (core === nothing || jetls === nothing) && return manifest
    revise = get(jetls.deps, "Revise", nothing)
    revise === nothing || (core.deps["Revise"] = revise)
    return manifest
end

function _entry_source(entry::Pkg.Types.PackageEntry, manifest_file::String)
    path = entry.path
    path === nothing || return Dict("path" => abspath(dirname(manifest_file), path))
    repo = entry.repo
    repo.source === nothing && return nothing
    source = Dict("url" => repo.source, "rev" => something(repo.rev, string(entry.tree_hash)))
    repo.subdir === nothing || (source["subdir"] = repo.subdir)
    return source
end

"""
The packages JETLS vendors that the manifest `tool` has at other revisions than JETLS pins.
Analysis environments take them from `tool`, so they would analyze with parts of two releases.
"""
function _stale_vendored(tool::Pkg.Types.EnvCache)
    jetls = tool.manifest[_JETLS]
    project = Pkg.Types.projectfile_path(Pkg.Operations.source_path(tool.manifest_file, jetls)::String)
    stale = String[]
    for (name, source) in get(TOML.parsefile(something(project)), "sources", Dict{String,Any}())
        uuid = get(jetls.deps, name, nothing)
        (uuid === nothing || !haskey(source, "rev") || !haskey(tool.manifest, uuid)) && continue
        repo = tool.manifest[uuid].repo
        (repo.rev, repo.subdir) == (source["rev"], get(source, "subdir", nothing)) || push!(stale, name)
    end
    return sort!(stale)
end

"""
Fail unless the project JETSweep was loaded from has the analyzer installed, which a
checkout lacks until it is instantiated, with the packages JETLS vendors at the revisions it
pins: when a pull moves JETSweep's JETLS pin, `Pkg.resolve` keeps them where they were.
"""
function _require_tool()
    tool = Pkg.Types.EnvCache(tool_project())
    pending, seen = [_JETLS, _TESTRUNNER], Set{UUID}()
    installed = true
    while installed && !isempty(pending)
        uuid = pop!(pending)
        uuid in seen && continue
        push!(seen, uuid)
        entry = get(tool.manifest, uuid, nothing)
        entry === nothing && (installed = false; break)
        path = Pkg.Operations.source_path(tool.manifest_file, entry)
        installed = path !== nothing && isdir(path) && Pkg.Operations.check_artifacts_downloaded(path)
        installed && append!(pending, values(entry.deps))
    end
    directory = Base.shell_escape(dirname(tool.project_file))
    installed || error("JETSweep's project $directory is not instantiated; run ",
                       "`julia --project=$directory -e 'using Pkg; Pkg.instantiate()'` first")
    stale = _stale_vendored(tool)
    isempty(stale) || error("JETSweep's project $directory has packages JETLS vendors at other ",
                            "revisions than it pins ($(join(stale, ", "))); run ",
                            "`julia --project=$directory -e 'using Pkg; Pkg.update()'` first")
    return nothing
end

"""
Add the analyzer to a scratch environment: JETLS with its Revise-based package analysis
enabled (see `_supply_revise!`), and TestRunner, which JETLS requires as a direct dependency.
Resolving tool and target together gives packages they share one version for both.
"""
function _add_tool!(project::Dict, preferences::Dict, manifest)
    tool = Pkg.Types.EnvCache(tool_project())
    for (uuid, entry) in tool.manifest
        haskey(manifest, uuid) || (manifest[uuid] = _absolute!(deepcopy(entry), tool.manifest_file))
    end
    mergewith!((a, _) -> a, manifest.registries, deepcopy(tool.manifest.registries))
    sources = get!(project, "sources", Dict{String,Dict{String,String}}())
    for uuid in (_JETLS, _TESTRUNNER)
        entry = tool.manifest[uuid]
        name = entry.name::String
        _merge_dep!(project["deps"], name, uuid)
        source = _entry_source(entry, tool.manifest_file)
        source === nothing || haskey(sources, name) || (sources[name] = source)
    end
    get!(project, "extras", Dict{String,String}())["JETLSCore"] = string(_JETLSCORE)
    preferences["JETLSCore"] = merge(get(preferences, "JETLSCore", Dict{String,Any}()), Dict("JETLS_DEV_MODE" => true))
    # Pkg applies root compat bounds by name, which would also constrain JETLS's privately
    # vendored namesakes, such as its own JET and Revise. Check those bounds after resolution
    # instead.
    named = merge(project["deps"], get(project, "extras", Dict{String,String}()))
    compat = get(project, "compat", Dict{String,String}())
    deferred = Dict{String,String}()
    for name in collect(keys(compat))
        name == "julia" && continue
        any(entry -> entry.name == name && string(entry.uuid) != get(named, name, ""), values(manifest)) &&
            (deferred[name] = pop!(compat, name))
    end
    return deferred
end

function _check_deferred(env, deferred::Dict{String,String})
    for (name, bound) in deferred
        uuid = get(env.project.deps, name, nothing)
        uuid === nothing && continue
        version = env.manifest[uuid].version
        version === nothing || version in Pkg.Types.semver_spec(bound) ||
            error("$name $version does not satisfy its compat bound $(repr(bound))")
    end
end

"""
    prepare(context, directory; instantiate=true) -> Environment

Write the analysis environment for `context` into the empty `directory`: the combined
dependencies, sources, compat bounds and effective preferences of its projects, together
with the analyzer, resolved from their existing manifests where possible. With
`instantiate`, missing packages are downloaded; otherwise resolution considers installed
versions only. Dependency build scripts never run; see also `precompile_environment`.
"""
function prepare(context::Context, directory::String; instantiate::Bool=true)
    directory = abspath(directory)
    isdir(directory) && !isempty(readdir(directory)) &&
        return Environment(:failed, directory, "preparation directory is not empty: $directory")
    # Undeclared imports are added if they resolve; failing that, those of the workspace;
    # failing that, none, so that what is declared can still be analyzed.
    workspace = filter(((_, path),) -> !isempty(path), context.imports)
    failure = ""
    for imports in unique([context.imports, workspace, Dict{String,String}()])
        environment = _prepared(Context(context.project, context.owner, context.test, context.triggers, imports),
                                directory, instantiate)
        if !ready(environment) && !isempty(imports)
            isempty(failure) && (failure = first(split(environment.message, '\n')))
            rm(directory; recursive=true, force=true)
            continue
        end
        ready(environment) && !isempty(context.imports) || return environment
        deps = TOML.parsefile(joinpath(directory, "Project.toml"))["deps"]
        added = sort!([name for name in keys(imports) if haskey(deps, name)])
        dropped = sort!([name for name in keys(context.imports) if !(name in added)])
        notes = String[]
        isempty(added) || push!(notes, "It adds packages imported without being declared: $(join(added, ", ")).")
        manifest = Pkg.Types.read_manifest(joinpath(directory, "Manifest.toml"))
        installed = Pkg.OFFLINE_MODE[] || !instantiate
        for name in added
            uuid = UUID(deps[name])
            isempty(imports[name]) && haskey(manifest, uuid) || continue
            note = _held_back(name, manifest[uuid].version, _newest(uuid; installed); installed)
            note === nothing || push!(notes, note)
        end
        isempty(dropped) || push!(notes, "Packages imported without being declared that could not be added: " *
            join(dropped, ", ") * (isempty(failure) ? "." : " ($failure)."))
        return Environment(:ready, directory, strip(join(notes, " ") * " " * environment.message))
    end
    error("unreachable: preparing without undeclared imports returns its environment")
end

function _prepared(context::Context, directory::String, instantiate::Bool)
    try
        mkpath(directory)
        envs = _context_envs(context)
        project, preferences = _scratch_project(context, envs)
        manifest = _refresh_paths!(_seed_manifest(envs), project, envs)
        deferred = _add_tool!(project, preferences, manifest)
        project_file = _write_toml(joinpath(directory, "Project.toml"), project)
        _write_toml(joinpath(directory, "LocalPreferences.toml"), preferences)
        env = Pkg.Types.EnvCache(project_file)
        # Supply the partial seed in memory: Pkg rejects an incomplete manifest on disk
        # before it can resolve the missing entries.
        env.manifest = manifest
        notes = String[]
        # Offline, Pkg resolves among the installed versions only.
        offline = Pkg.OFFLINE_MODE[]
        Pkg.offline(offline || !instantiate)
        try
            ctx = Pkg.Types.Context(; env)
            seed = deepcopy(env)
            try
                _resolve!(ctx; exact=true, download=instantiate)
            catch err
                err isa Pkg.Resolve.ResolverError || rethrow()
                ctx.env = deepcopy(seed)
                _resolve!(ctx; exact=false, download=instantiate)
                changed = sort!(["$(entry.name) $(entry.version) → $(ctx.env.manifest[uuid].version)"
                                 for (uuid, entry) in seed.manifest if haskey(ctx.env.manifest, uuid) &&
                                 entry.version !== nothing && entry.version != ctx.env.manifest[uuid].version])
                push!(notes, "The locked versions are incompatible with this context, so it was re-resolved" *
                    (isempty(changed) ? "." : ": " * join(changed, ", ") * "."))
            end
        catch err
            instantiate || err isa InterruptException ||
                error("downloads are disabled, and the installed packages do not satisfy this context: ",
                      sprint(showerror, err))
            rethrow()
        finally
            Pkg.offline(offline)
        end
        env = Pkg.Types.EnvCache(project_file)
        unavailable = _unavailable(env)
        isempty(unavailable) || error(instantiate ? unavailable : "$unavailable (downloads are disabled)")
        _check_deferred(env, deferred)
        return Environment(:ready, directory, join(notes, " "))
    catch err
        err isa InterruptException && rethrow()
        return Environment(:failed, directory, sprint(showerror, err))
    end
end

"""
Precompile the packages of a prepared environment for its workers, and return a note on
what failed, if anything. Workers load packages without package images from source. Pkg
reports failures of the project's own dependencies only, so the analyzer's is checked here.
"""
function precompile_environment(directory::String)
    try
        env = Pkg.Types.EnvCache(joinpath(directory, "Project.toml"))
        Pkg.precompile(Pkg.Types.Context(; env), Pkg.Types.PackageSpec[]; already_instantiated=true, warn_loaded=false)
        _analyzer_precompiled(directory) && return ""
        return "The analyzer failed to precompile and loads from source in every worker."
    catch err
        err isa InterruptException && rethrow()
        return "Some packages failed to precompile and load from source: " * first(split(sprint(showerror, err), '\n'))
    end
end

"Whether JETLSCore has a package image its workers can load in the environment at `directory`."
function _analyzer_precompiled(directory::String)
    project, path = Base.ACTIVE_PROJECT[], copy(LOAD_PATH)
    try
        Base.ACTIVE_PROJECT[] = joinpath(directory, "Project.toml")
        append!(empty!(LOAD_PATH), ["@", "@stdlib"])
        return Base.isprecompiled(Base.PkgId(_JETLSCORE, "JETLSCore"))
    finally
        Base.ACTIVE_PROJECT[] = project
        append!(empty!(LOAD_PATH), path)
    end
end
