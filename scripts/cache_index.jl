# The local inference cache of an analysis, indexed by method instance. analyze.jl includes this file into the worker,
# where `CC` is the compiler JET analyzes with, and every analyzer's lookup goes through `indexed_cache_lookup` (the
# `cache_lookup` method at the end); the tests include it in a process of their own.
#
# Inference keeps the results of constant propagation in a local cache, a vector that it appends a result to for
# every call it propagates constants into, and `CC.cache_lookup` scans that vector whole at every such call, skipping
# the results of other method instances. JET's analyzers propagate constants into every call that has any (its
# `aggressive_constant_propagation`), so one analysis of a large call graph holds 10^5 results and more, and its
# lookups take time that grows with the square of their number: JET's analysis of a mesher's pipeline (122,000 results)
# spent 84 % of its time in that scan, and of a CFD solver's (168,000) 90 %. `indexed_cache_lookup` scans only the
# results of the method instance it looks up, in the order the cache holds them, so it finds what the whole scan finds:
# the same result, or `missing` where only a result that hit a limit (a tombstone) matches, or `nothing`.

"The results of `cache`, a local inference cache, by method instance, up to its `indexed`-th result, `last`."
mutable struct CacheIndex
    const cache::Vector{CC.InferenceResult}
    indexed::Int
    last::Union{Nothing,CC.InferenceResult}
    const results::IdDict{Core.MethodInstance,Vector{CC.InferenceResult}}
end
CacheIndex(cache::Vector{CC.InferenceResult}) =
    CacheIndex(cache, 0, nothing, IdDict{Core.MethodInstance,Vector{CC.InferenceResult}}())

"The task-local storage key of the indexes of the caches the task used last, the latest first."
const CACHE_INDEXES = :jetsweep_cache_indexes
"How many caches' indexes a task keeps: an analysis uses one cache at a time, a new one in each new world."
const KEPT_INDEXES = 4

"""
    cache_index(cache) -> CacheIndex

The index of the local inference cache `cache`, with every result the cache holds. Inference only appends to a local
cache, so the index takes the results appended since it last looked; a cache that no longer holds the last result it
took where it took it (emptied, or cut and filled again) is indexed again from its first. Each task keeps the indexes of
the `KEPT_INDEXES` caches it used last; an analysis uses its cache in one task (JET gives concurrent analyses caches of
their own), so an index is never shared between tasks.
"""
function cache_index(cache::Vector{CC.InferenceResult})
    indexes = get!(Vector{CacheIndex}, task_local_storage(), CACHE_INDEXES)::Vector{CacheIndex}
    at = findfirst(index -> index.cache === cache, indexes)
    if at === 1
        index = indexes[1]
    else
        index = at === nothing ? CacheIndex(cache) : popat!(indexes, at)
        length(indexes) >= KEPT_INDEXES && pop!(indexes)
        pushfirst!(indexes, index)
    end
    n = length(cache)
    if index.indexed > 0 && (n < index.indexed || cache[index.indexed] !== index.last)
        index.indexed = 0
        empty!(index.results)
    end
    for i in index.indexed+1:n
        result = cache[i]
        push!(get!(Vector{CC.InferenceResult}, index.results, result.linfo), result)
    end
    index.indexed = n
    index.last = n == 0 ? nothing : cache[n]
    return index
end

"""
    indexed_cache_lookup(𝕃, mi, given_argtypes, cache)

`CC.cache_lookup` of `mi` at `given_argtypes` in the local inference cache `cache`, scanning only the results of `mi`
(`cache_index`), in the cache's order: what the scan of the whole cache returns.
"""
function indexed_cache_lookup(𝕃::CC.AbstractLattice, mi::Core.MethodInstance, given_argtypes::Vector{Any},
                              cache::Vector{CC.InferenceResult})
    results = get(cache_index(cache).results, mi, nothing)
    results === nothing && return nothing
    return @invoke CC.cache_lookup(𝕃::CC.AbstractLattice, mi::Core.MethodInstance, given_argtypes::Vector{Any},
                                   results::Vector{CC.InferenceResult})
end

# Inference's lattices are `InferenceLattice`s, so this method is more specific than inference's own, which
# `indexed_cache_lookup` calls on the results of the one method instance.
CC.cache_lookup(𝕃::CC.InferenceLattice, mi::Core.MethodInstance, given_argtypes::Vector{Any},
                cache::Vector{CC.InferenceResult}) = indexed_cache_lookup(𝕃, mi, given_argtypes, cache)
