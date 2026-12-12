# The worker's lookups in a local inference cache (scripts/cache_index.jl): by method instance, they find what
# inference's scan of the whole cache finds.
@testitem "A local inference cache is looked up by method instance, as the whole scan finds" setup=[Analyzer] begin
    mktempdir() do directory
        context = JETSweep.Context("", "", false, Dict{String,String}())
        environment = JETSweep.prepare(context, joinpath(directory, "environment"); instantiate=false)
        @test JETSweep.ready(environment)
        # Run where the workers run, with the compiler JET analyzes with: each query of each step, looked up in the
        # step's caches by `indexed_cache_lookup` and by inference's own scan (`cache_lookup` of an `AbstractLattice`),
        # printed as the step, the query and whether both found the same (`===`), and what they found; then whether an
        # analysis's lookups went through the index.
        script = joinpath(directory, "lookups.jl")
        write(script, raw"""
            module Lookups
            using JETLS
            const LS = Base.require(JETLS, :JETLSCore)
            const JET = LS.JET
            const CC = JET.CC
            include(ARGS[1])
            const 𝕃 = CC.InferenceLattice(CC.BaseInferenceLattice.instance)
            f(x::Int, y::Int) = x + y
            g(x::Int, y::Int) = x - y
            h(xs::Int...) = sum(xs)
            instance(fn, types) = CC.specialize_method(which(fn, types), Tuple{typeof(fn),types...}, Core.svec())
            const F, G = instance(f, (Int, Int)), instance(g, (Int, Int))
            const H = CC.specialize_method(which(h, (Int, Int)), Tuple{typeof(h),Vararg{Int}}, Core.svec())
            # a result of `mi` whose second argument is the constant `c` (overridden), or of no constant (`nothing`)
            function result(mi, c; tombstone=false, overridden=true)
                types = Any[mi.specTypes.parameters[1], c === nothing ? Int : CC.Const(c), Int]
                r = CC.InferenceResult(mi, types, overridden ? BitVector([false, true, false]) : nothing)
                r.tombstone = tombstone
                return r
            end
            vararg(c) = CC.InferenceResult(H, Any[typeof(h), CC.Const(c), Vararg{Int}], BitVector([false, true, false]))
            name(x) = x === nothing ? "nothing" : x === missing ? "missing" :
                "$(x.linfo.def.name) $(x.argtypes[2])$(x.tombstone ? " tombstone" : "")"
            function compare(step, caches)
                for cache in caches, mi in (F, G, H), c in 1:7, n in (mi === H ? (3, 4) : (3,))
                    # (a query of another arity than its results' is of a vararg instance alone, as inference makes)
                    given = n == 3 ? Any[mi.specTypes.parameters[1], CC.Const(c), Int] :
                                     Any[mi.specTypes.parameters[1], CC.Const(c), CC.Const(c), Int]
                    indexed = indexed_cache_lookup(𝕃, mi, given, cache)
                    whole = @invoke CC.cache_lookup(𝕃::CC.AbstractLattice, mi::Core.MethodInstance,
                                                    given::Vector{Any}, cache::Vector{CC.InferenceResult})
                    println(step, " ", mi.def.name, " ", c, " ", n, " ", indexed === whole, " ", name(whole))
                end
            end
            # results of three instances interleaved; one of no constant, which no lookup returns; a tombstone before
            # a result of the same arguments, and one alone; a vararg instance's results at two arities
            cache = CC.InferenceResult[result(F, 1), result(G, 1), result(F, 2), result(F, nothing; overridden=false),
                                       result(F, 4; tombstone=true), result(G, 2), vararg(1), result(F, 4),
                                       result(G, 5; tombstone=true), result(F, 3), result(F, 3)]
            push!(cache, CC.InferenceResult(H, Any[typeof(h), CC.Const(2), CC.Const(2), Int],
                                            BitVector([false, true, true, false])))
            compare("first", (cache,))
            # results appended after a lookup
            append!(cache, [result(G, 6), result(F, 6), vararg(7)])
            compare("appended", (cache,))
            # caches used in turn, more than a task keeps the indexes of
            others = [CC.InferenceResult[result(F, k), result(G, k + 1)] for k in 1:5]
            for round in 1:2, other in others
                compare("turn", (other, cache))
            end
            # a cache emptied and filled again: to fewer results than it held, and to more
            empty!(cache)
            append!(cache, [result(G, 3), result(F, 7; tombstone=true)])
            compare("refilled", (cache,))
            empty!(cache)
            append!(cache, [result(G, 3), result(F, 7; tombstone=true), (result(G, k) for k in 10:30)...])
            compare("cut", (cache,))
            # JETLS's analyzer looks its results up through the index: the task keeps an index of its local cache
            # afterwards.
            # (Its inference runs in the caller's world, as the worker's analyses do, after analyze.jl defines the
            # method; that of JET's own analyzers in the world JET was loaded in, before it.)
            probe(x::Float64) = round(x; digits=2) + parse(Float64, string(x, "a", 1))
            empty!(get!(Vector{CacheIndex}, task_local_storage(), CACHE_INDEXES))
            analyzer = LS.LSAnalyzer(LS.ScriptAnalysisEntry(LS.filepath2uri(@__FILE__)))
            JET.analyze_and_report_call!(analyzer, probe, (Float64,))
            kept = task_local_storage(CACHE_INDEXES)::Vector{CacheIndex}
            println("analysis ", any(index -> index.indexed > 0, kept))
            end
            """)
        command = JETSweep.julia_command(script, [joinpath(JETSweep._SCRIPTS, "cache_index.jl")];
                                         project=environment.dir, threads=1)
        output = read(command, String)
        lines = split(chomp(output), '\n')
        @test last(lines) == "analysis true"
        rows = [split(line, ' '; limit=6) for line in lines[1:end-1]]
        @test length(rows) == (7 + 7 + 14) * (1 + 1 + 2 * 5 * 2 + 1 + 1)
        @test all(row -> row[5] == "true", rows)
        found(step, fn, c, n=3) = only(unique(row[6] for row in rows if row[1:4] == [step, fn, string(c), string(n)]))
        # What the scan finds, so that the comparison covers each of its outcomes.
        @test found("first", "f", 1) == "f Core.Const(1)"
        @test found("first", "f", 3) == "f Core.Const(3)"                   # the first of two
        @test found("first", "f", 4) == "f Core.Const(4)"                   # past a tombstone
        @test found("first", "g", 5) == "missing"                           # a tombstone alone
        @test found("first", "f", 5) == "nothing"
        @test found("first", "h", 1) == "h Core.Const(1)"
        @test found("first", "h", 2, 4) == "h Core.Const(2)"                # the other arity
        @test found("first", "f", 6) == "nothing"
        @test found("appended", "f", 6) == "f Core.Const(6)"
        @test found("appended", "h", 7) == "h Core.Const(7)"
        @test found("refilled", "f", 1) == "nothing"
        @test found("refilled", "g", 3) == "g Core.Const(3)"
        @test found("refilled", "f", 7) == "missing"
        @test found("cut", "f", 1) == "nothing"
        @test found("cut", "f", 7) == "missing"
        @test found("cut", "g", 3) == "g Core.Const(3)"
    end
end
