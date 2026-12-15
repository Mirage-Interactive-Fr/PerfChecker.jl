import SnoopCompile

function _analyze_scenario(::Val{:snoopcompile}, case, options)
    # SnoopCompile reexports the core instrumentation macros on the supported 3.x line.
    result = SnoopCompile.@snoop_inference SharedScenarioRuntime.once(case)
    total = SnoopCompile.inclusive(result)
    return Dict{String, Any}("status" => "complete",
        "measurements" => Dict("inference_seconds" => Float64(total)),
        "analysis_scope" => "first complete scenario lifecycle in diagnostic process",
        "findings" => [_analyzer_finding(
            "compilation.inference", sprint(show, result);
            evidence = Dict("inference_seconds" => Float64(total)))])
end

function _analyze_scenario(::Val{:invalidations}, _, options)
    # Loading the source inside the instrumentation captures new method definitions.
    invalidations = SnoopCompile.@snoop_invalidations begin
        case = SharedScenarioRuntime.load_case(options["scenario"])
        Base.invokelatest(SharedScenarioRuntime.once, case)
    end
    trees = SnoopCompile.invalidation_trees(invalidations)
    findings = Dict{String, Any}[]
    for tree in Iterators.take(Iterators.reverse(trees), 64)
        method = tree.method
        push!(findings,
            _analyzer_finding("compilation.invalidation",
                string(tree.reason, " ", method);
                file = method isa Method ? string(method.file) : "",
                line = method isa Method ? Int(method.line) : 0))
    end
    return Dict{String, Any}("status" => "complete", "correctness" => "passed",
        "measurements" => Dict("invalidation_trees" => length(trees)),
        "analysis_scope" => "scenario loading and first lifecycle, up to 64 root causes",
        "findings" => findings)
end
