module Witness

export twice

twice(x::Int) = 2x
package_failure(x::Int) = sin("package failure") + x

# A struct of the name and the field of nested.jl's, in a module of its own.
module Shadow
struct Loose
    value
end
end

struct Suppressed
    value # jetls: disable-line=definition/abstract-field
end

include("nested.jl")

if false
    include("inactive.jl")
end

end
