using Test, PerfChecker, JET, AllocCheck

include("shared_analyzers.jl")

@testset "SnoopCompile lifecycle and correctness" begin
    project = isempty(ARGS) ? dirname(Base.active_project()) : only(ARGS)
    @test isfile(joinpath(pkgdir(PerfChecker), "providers", "SnoopCompile", "adapter.jl"))
    mktempdir() do directory
        source = joinpath(directory, "cases.jl")
        write(source, """
        dispatch_target(x) = x
        call_target(x) = dispatch_target(x)
        call_target(1)
        dispatch_target(x::Int) = x + 1
        healthy(p) = (prepare=()->[1,2,3], operation=sum, verify=(x,r)->r==6)
        incorrect(p) = (prepare=()->[1,2,3], operation=sum, verify=(x,r)->false)
        """)
        catalog = ScenarioCatalog(directory,
            [ScenarioSpec(name; source, factory = name)
             for name in ("healthy", "incorrect")])
        result = diagnose(catalog; project,
            tools = [:snoopcompile], timeout = 180)
        healthy = only(filter(r -> r["scenario"] == "healthy", result["records"]))
        incorrect = only(filter(r -> r["scenario"] == "incorrect", result["records"]))
        @test healthy["status"] == "complete"
        @test healthy["correctness"] == "passed"
        @test healthy["controller_loaded"] === false
        @test healthy["measurements"]["inference_seconds"] >= 0
        @test incorrect["status"] == "invalid"
        @test incorrect["correctness"] == "failed"
        trees = diagnose(catalog; project,
            tools = [:invalidations], timeout = 180)["records"]
        @test trees[1]["measurements"]["invalidation_trees"] > 0
        @test any(
            f -> f["rule_id"] == "compilation.invalidation" &&
                occursin("dispatch_target", f["message"]),
            trees[1]["findings"])
        @test trees[1]["controller_loaded"] === false
        @test trees[1]["correctness"] == "passed"
        @test trees[2]["correctness"] == "failed"
    end
end
