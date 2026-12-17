# Checks TagBot's observable behaviour against recorded results.
#
# Run these in the Docker image with `make test-docker`. Names of scenarios can be given as
# arguments to run only those. Set TAGBOT_RECORD=1 to record new expected results.

using Base64, JSON, MbedTLS, SHA, Sockets, Test, YAML

include("world.jl")
include("runner.jl")
include("scenarios.jl")

function run_scenario(name::String)
    # The socket of ssh-agent needs a short path.
    return mktempdir("/tmp") do root
        w = World(realpath(root); gitlab=startswith(name, "gitlab"))
        try
            SCENARIOS[name](w)
        finally
            close(w)
        end
    end
end

function check_scenario(name::String, result::Dic, raw::String)
    path = joinpath(@__DIR__, "expected", "$name.json")
    reads = pop!(result, "reads")
    unexpected = filter(w -> w["status"] == 418, result["writes"])
    if !isempty(get(ENV, "TAGBOT_RECORD", ""))
        @test isempty(unexpected)
        return write(path, JSON.json(merge(result, Dic("reads" => reads)), 2), '\n')
    end
    expected = JSON.parsefile(path; dicttype=Dic)
    max_reads = pop!(expected, "reads")
    ok = isempty(unexpected) && result == expected && reads <= max_reads
    ok || println("Output of $name:\n$raw")
    @test isempty(unexpected)
    for key in union(keys(expected), keys(result))
        @test get(result, key, nothing) == get(expected, key, nothing)
    end
    # An implementation may save requests, but not make more of them.
    @test reads <= max_reads
end

names = isempty(ARGS) ? sort(collect(keys(SCENARIOS))) : ARGS
results = asyncmap(names; ntasks=Sys.CPU_THREADS) do name
    try
        run_scenario(name)
    catch e
        CapturedException(e, catch_backtrace())
    end
end

@testset "conformance" begin
    @testset "$name" for (name, result) in zip(names, results)
        result isa CapturedException && throw(result)
        check_scenario(name, result...)
    end
    recorded = chopsuffix.(readdir(joinpath(@__DIR__, "expected")), ".json")
    @test sort(recorded) == sort(collect(keys(SCENARIOS)))
end
