const SCENARIO_CATALOG_SCHEMA = "perfchecker-scenario-catalog/1"

# Legacy FeatureSpec suites use the same lifecycle for their timing collectors.
# The worker imports only this standalone runtime and the selected timing package.
function _fresh_feature_setup(options)
    runtime = joinpath(@__DIR__, "scenario_runtime.jl")
    oracle = get(options, :feature_oracle, "")
    oracle_required = get(options, :feature_oracle_required, true)
    return quote
        isdefined(Main, :SharedScenarioRuntime) || include($runtime)
        _perfchecker_shared_case = let
            oracle_name = Symbol($oracle)
            case = (
                prepare = () -> isdefined(Main, :perf_setup) ? Main.perf_setup() : nothing,
                operation = state -> Main.perf_workload(state),
                synchronize = (state, result) -> isdefined(Main, :perf_synchronize) ?
                                                 Main.perf_synchronize(state, result) :
                                                 nothing,
                verify = (state, result) -> if isempty($oracle) || (!$oracle_required &&
                                                !isdefined(Main, oracle_name))
                    true
                else
                    oracle = getfield(Main, oracle_name)
                    value = applicable(oracle, state, result) ? oracle(state, result) :
                            applicable(oracle, state) ? oracle(state) : oracle()
                    if value isa NamedTuple || value isa AbstractDict
                        evidence = Dict(string(k) => v for (k, v) in pairs(value))
                        lowercase(string(get(evidence, "status", "passed"))) in (
                            "pass", "passed", "valid", "available", "supported", "ok")
                    else
                        value === true || value === nothing || value isa AbstractString
                    end
                end,
                cleanup = state -> isdefined(Main, :perf_cleanup) ?
                                   Main.perf_cleanup(state) : nothing)
            case
        end
    end
end

function _fresh_feature_expression(options, collector)
    setup = _fresh_feature_setup(options)
    count = something(get(options, :samples, 10), 10)
    seconds = something(get(options, :seconds, 5), 5)
    benchmark_options = (;
        (k => options[k] for k in (:overhead, :gctrial, :gcsample,
                                 :time_tolerance, :memory_tolerance) if haskey(options, k))...)
    gc = get(options, :gc, true)
    return quote
        $setup
        if $(collector == :benchmark)
            Base.invokelatest(
                SharedScenarioRuntime.measure_benchmark, _perfchecker_shared_case, $count;
                raw = true, seconds = $seconds, options = $benchmark_options)
        else
            Base.invokelatest(
                SharedScenarioRuntime.measure_chairmark, _perfchecker_shared_case, $count;
                raw = true, seconds = $seconds, gc = $gc)
        end
    end
end

function _fresh_profile_evaluation(instrumented::Expr)
    return quote
        let _perfchecker_evaluation = SharedScenarioRuntime.prepare(_perfchecker_shared_case)
            try
                _perfchecker_observation = $instrumented
                SharedScenarioRuntime.verify!(_perfchecker_evaluation)
                _perfchecker_observation
            finally
                SharedScenarioRuntime.cleanup!(_perfchecker_evaluation)
            end
        end
    end
end

"""
    ScenarioSpec(id; source, factory="make_case", implementation="default",
                 parameters=Dict(), fixtures=String[], collectors=[:benchmark],
                 repeatable=false, requirements=String[], allocation_sample_rate=1.0)

Declare a Julia workload and correctness protocol shared by measurement and
diagnostic workers. `id` and `implementation` form the scenario identity;
`factory` is a possibly dotted Julia function name in the existing `source` file.
The constructor resolves source and fixture paths, checks their existence and
validates TOML-compatible `parameters`. It does not include the source or invoke
the factory. `requirements` lists packages that must already be available to the
worker; packages are not installed implicitly.

The factory receives the parameter dictionary and returns a named tuple with
callbacks `prepare()`,
`operation(state)` and `verify(state, result)`. Verification must return `true`.
Optional `synchronize(state, result)` belongs to the operation boundary;
`cleanup(state)` releases state when Julia unwinds normally, including operation
or verification errors. Forced worker termination cannot guarantee an arbitrary
user cleanup callback, so externally owned files must remain recoverable. An
optional `availability()` callback returns `(available=Bool, reason=String)` and
can mark the workload unavailable before measurement.

`collectors` is a nonempty selection of `:benchmark`, `:chairmark`, `:profile`,
`:wall_profile` and `:profile_alloc`. The wall-time task profiler requires Julia
1.12 or newer. Each run prepares a fresh worker and preserves its collector
identity. `repeatable` records the workload's declared repeatability; it does not
prove it or bypass the correctness oracle. Empty or unsupported collector
selections are rejected; repeated collector values are normalized to one entry.
Set `allocation_sample_rate` in (0, 1] to sample allocation stacks, with 1.0
recording every event by default. A lower rate requires `:profile_alloc` and
leaves separately measured allocation bytes and count unchanged.

```julia
spec = ScenarioSpec("sum_squares"; source="perf/cases.jl",
    factory="make_sum_case", collectors=[:benchmark, :profile_alloc],
    parameters=Dict("length" => 1000), requirements=["Example"])
# The source factory has not run; select a prepared worker project before execution.
```
"""
struct ScenarioSpec
    id::String
    source::String
    factory::String
    implementation::String
    parameters::Dict{String, Any}
    fixtures::Vector{String}
    collectors::Vector{Symbol}
    repeatable::Bool
    requirements::Vector{String}
    allocation_sample_rate::Float64

    function ScenarioSpec(id, source, factory, implementation, parameters, fixtures,
            collectors, repeatable, requirements, allocation_sample_rate)
        rate = SharedScenarioRuntime.validate_allocation_sample_rate(allocation_sample_rate)
        rate == 1.0 || :profile_alloc in collectors ||
            throw(ArgumentError("allocation_sample_rate requires the :profile_alloc collector"))
        return new(id, source, factory, implementation, parameters, fixtures,
            collectors, repeatable, requirements, rate)
    end
end

function ScenarioSpec(id, source, factory, implementation, parameters, fixtures,
        collectors, repeatable, requirements)
    ScenarioSpec(id, source, factory, implementation, parameters,
        fixtures, collectors, repeatable, requirements, 1.0)
end

function ScenarioSpec(id::String, source::String, factory::String, implementation::String,
        parameters::Dict{String, Any}, fixtures::Vector{String},
        collectors::Vector{Symbol}, repeatable::Bool)
    ScenarioSpec(id, source, factory, implementation, parameters,
        fixtures, collectors, repeatable, String[])
end

function ScenarioSpec(id::AbstractString; source::AbstractString,
        factory::AbstractString = "make_case", implementation::AbstractString = "default",
        parameters::AbstractDict = Dict(), fixtures = String[],
        collectors = [:benchmark], repeatable::Bool = false, requirements = String[],
        allocation_sample_rate = 1.0)
    isempty(id) && throw(ArgumentError("scenario id must not be empty"))
    isempty(implementation) && throw(ArgumentError("implementation must not be empty"))
    all(part -> occursin(r"^[A-Za-z_][A-Za-z_0-9!]*$", part), split(factory, '.')) ||
        throw(ArgumentError("factory must be a dotted Julia identifier"))
    isfile(source) || throw(ArgumentError("scenario source does not exist: $source"))
    selected = Symbol.(collect(collectors))
    !isempty(selected) &&
        all(c -> c in (:benchmark, :chairmark, :profile, :wall_profile, :profile_alloc),
            selected) ||
        throw(ArgumentError("unsupported or empty scenario collectors"))
    all(isfile, fixtures) || throw(ArgumentError("scenario fixture does not exist"))
    params = Dict{String, Any}(string(k) => v for (k, v) in pairs(parameters))
    # This is also the process-boundary validation: no executable expressions or closures.
    TOML.print(IOBuffer(), Dict("parameters" => params))
    return ScenarioSpec(
        String(id), abspath(source), String(factory), String(implementation),
        params, abspath.(String.(fixtures)), unique(selected),
        repeatable, String.(requirements), allocation_sample_rate)
end

"""
    ScenarioCatalog(root::AbstractString, scenarios::AbstractVector{ScenarioSpec})

Store an absolute package root and a copied vector of explicitly declared
scenarios. Reject duplicate `(id, implementation)` identities. Construction does
not discover tests, evaluate source or prepare dependencies. Proposals returned
by [`discover`](@ref) are not executable catalog members until the caller defines
their factory and correctness protocol.

```jldoctest
julia> catalog = ScenarioCatalog(pwd(), ScenarioSpec[]);

julia> isempty(catalog.scenarios)
true
```
"""
struct ScenarioCatalog
    root::String
    scenarios::Vector{ScenarioSpec}
    function ScenarioCatalog(root::String, scenarios::Vector{ScenarioSpec})
        allunique((s.id, s.implementation) for s in scenarios) ||
            throw(ArgumentError("duplicate scenario/implementation identity"))
        new(abspath(root), copy(scenarios))
    end
end

function ScenarioCatalog(root::AbstractString, scenarios::AbstractVector{ScenarioSpec})
    keys = [(s.id, s.implementation) for s in scenarios]
    allunique(keys) || throw(ArgumentError("duplicate scenario/implementation identity"))
    return ScenarioCatalog(abspath(root), collect(scenarios))
end

function _scenario_dict(spec::ScenarioSpec)
    scenario = Dict{String, Any}("id" => spec.id, "source" => spec.source,
        "factory" => spec.factory, "implementation" => spec.implementation,
        "parameters" => spec.parameters, "fixtures" => spec.fixtures,
        "collectors" => string.(spec.collectors), "repeatable" => spec.repeatable, "requirements" => spec.requirements)
    spec.allocation_sample_rate == 1.0 ||
        (scenario["allocation_sample_rate"] = spec.allocation_sample_rate)
    return scenario
end

"""
    scenario_catalog_dict(catalog::ScenarioCatalog) -> Dict{String, Any}

Return a `perfchecker-scenario-catalog/1` object containing the absolute `root` and each
scenario's identity, factory, parameters, source, fixtures, collectors and
requirements. This conversion neither writes TOML nor runs the factory. Absolute
paths describe this local catalog; use relative paths deliberately when preparing
a catalog file for another machine.
"""
scenario_catalog_dict(catalog::ScenarioCatalog) = Dict{String, Any}(
    "schema_version" => SCENARIO_CATALOG_SCHEMA, "root" => catalog.root,
    "scenarios" => _scenario_dict.(catalog.scenarios))

"""
    load_scenario_catalog(path::AbstractString) -> ScenarioCatalog

Parse a TOML file with schema `perfchecker-scenario-catalog/1`. Resolve `root`, scenario
`source` and fixture paths against the catalog file's directory, then validate
each [`ScenarioSpec`](@ref). Missing files, unsupported collectors and duplicate
identities are errors. Parsing does not include package or test source, run the
factory, or install its dependencies. Prepare the selected worker `project`
before calling [`run_scenarios`](@ref) or [`diagnose`](@ref).
"""
function load_scenario_catalog(path::AbstractString)
    payload = TOML.parsefile(path)
    get(payload, "schema_version", "") == SCENARIO_CATALOG_SCHEMA ||
        throw(ArgumentError("unsupported scenario catalog schema"))
    base = dirname(abspath(path))
    root = normpath(joinpath(base, get(payload, "root", ".")))
    cases = ScenarioSpec[]
    for item in get(payload, "scenarios", Any[])
        push!(cases,
            ScenarioSpec(item["id"];
                source = normpath(joinpath(base, item["source"])),
                factory = get(item, "factory", "make_case"),
                implementation = get(item, "implementation", "default"),
                parameters = get(item, "parameters", Dict()),
                fixtures = [normpath(joinpath(base, f))
                            for f in get(item, "fixtures", String[])],
                collectors = Symbol.(get(item, "collectors", ["benchmark"])),
                repeatable = get(item, "repeatable", false), requirements = get(
                    item, "requirements", String[]),
                allocation_sample_rate = get(item, "allocation_sample_rate", 1.0)))
    end
    return ScenarioCatalog(root, cases)
end

"""
    CancellationToken()

Create a thread-safe, initially unrequested cancellation token for scenario,
diagnostic or advisor operations. Pass the same token to the operation and call
[`cancel!`](@ref) from another task to request interruption. A requested token is
not reset automatically; use a new token for an independent operation.

Requesting cancellation does not wait for worker termination. Wait for the
operation's final status before accessing resources owned by its worker.

```jldoctest
julia> token = CancellationToken(); cancel!(token);

julia> token.requested[]
true
```
"""
mutable struct CancellationToken
    requested::Threads.Atomic{Bool}
end
CancellationToken() = CancellationToken(Threads.Atomic{Bool}(false))
"""
    cancel!(token::CancellationToken) -> nothing

Atomically record a cancellation request. Repeated calls are harmless. Worker
owners observe the request and perform their own shutdown and cleanup; this
function does not itself kill a process or wait for cleanup. A remote advisor
server may have its own interruption contract. Inspect the operation's returned
status and diagnostics rather than treating this request as completed shutdown.
"""
cancel!(token::CancellationToken) = (token.requested[] = true; nothing)

function _scenario_fingerprints(spec::ScenarioSpec)
    Dict{String, Any}(path => isfile(path) ? _sha256_file(path) : "missing"
    for path in [spec.source; spec.fixtures])
end

"""
    select_scenarios(catalog::ScenarioCatalog, selection::AbstractVector) -> ScenarioCatalog

Return a catalog containing the exact `"id"`/`"implementation"` pairs named by
the selection dictionaries, in selection order. Reject duplicate selections and
unknown identities. An empty selection returns an empty catalog. Filtering does
not execute factories or promote inferred candidates to declared scenarios.
"""
function select_scenarios(catalog::ScenarioCatalog, selection::AbstractVector)
    requested = [(String(item["id"]), String(item["implementation"])) for item in selection]
    allunique(requested) || throw(ArgumentError("duplicate scenario selection"))
    available = Dict((spec.id, spec.implementation) => spec for spec in catalog.scenarios)
    all(key -> haskey(available, key), requested) ||
        throw(ArgumentError("unknown scenario selection"))
    return ScenarioCatalog(catalog.root, [available[key] for key in requested])
end

function _scenario_bundle_paths(directory::AbstractString)
    isdir(directory) || throw(ArgumentError("scenario report directory does not exist"))
    return isfile(joinpath(directory, "manifest.json")) ? [String(directory)] :
           filter(
        path -> isfile(joinpath(path, "manifest.json")), readdir(directory; join = true))
end

"""
    read_scenario_runs(directory::AbstractString) -> Vector{RunBundle}

Read a scenario bundle directory, or its immediate child bundle directories,
using [`read_run_bundle`](@ref)'s integrity checks. Keep bundles whose manifest
contains scenario metadata. Reject a missing directory or a directory containing
no such bundles. This is not a recursive search and does not modify evidence or
rerun the workload; use [`list_run_bundles`](@ref) for broader discovery.
"""
function read_scenario_runs(directory::AbstractString)
    bundles = filter(bundle -> haskey(bundle.manifest, "scenario"),
        read_run_bundle.(_scenario_bundle_paths(directory)))
    isempty(bundles) && throw(ArgumentError("no shared scenario bundles found"))
    return bundles
end

function _stop_scenario_worker(process)
    process_running(process) || return
    if Sys.iswindows()
        stopped = run(pipeline(ignorestatus(`taskkill /PID $(getpid(process)) /T /F`);
            stdout = devnull, stderr = devnull))
        # libuv may not have observed exit yet after taskkill completed successfully.
        # A second TerminateProcess on that handle can fail with EACCES.
        success(stopped) && return
    else
        # The worker owns its process group (detach=true); never signal the controller's group.
        ccall(:kill, Cint, (Cint, Cint), -getpid(process), 9)
    end
    if process_running(process)
        try
            kill(process)
        catch error
            # Ignore only an observed concurrent exit; retain genuine stop failures.
            timedwait(() -> process_exited(process), 1; pollint = 0.01) == :ok ||
                rethrow(error)
        end
    end
end

function _advisor_worker_diagnostics(logpath::AbstractString)
    # Read only a bounded tail, and expose only fixed phase markers. Provider
    # output can contain credentials, prompts, local paths or transport headers.
    excerpt = open(logpath, "r") do io
        seekend(io)
        seek(io, max(0, position(io) - 8192))
        String(read(io))
    end
    phases = ("dependencies_loading", "request_loading", "provider_loading",
        "provider_loaded", "transport", "mcp_initialize", "mcp_initialized_notification",
        "mcp_tools_list", "mcp_tools_call", "mcp_discover", "mcp_session_release",
        "mcp_http_open", "mcp_stream_ready", "mcp_response_headers_wait",
        "mcp_response_body_read", "mcp_response_body_complete", "response_validation",
        "response_write", "failed", "complete")
    markers = String[]
    phase = "process_start"
    for line in split(excerpt, '\n')
        isascii(line) || continue
        matched = match(
            r"^PERFCHECKER_ADVISOR_PHASE ([a-z_]+) ([0-9]+\.[0-9]+(?:e[+-]?[0-9]+)?)$",
            line)
        matched === nothing && continue
        matched[1] in phases || continue
        matched[1] in ("failed", "response_write", "complete") || (phase = matched[1])
        push!(markers, line)
    end
    Dict{String, Any}("worker_phase" => phase, "worker_log_excerpt" => join(markers, '\n'))
end

function _scenario_process(request::AbstractDict; project::AbstractString,
        timeout::Real, cancellation::CancellationToken, diagnostic::Bool = false,
        threads::Integer = 1, advisor::Bool = false, testitems::Bool = false,
        allocation_source = nothing)
    timeout > 0 && isfinite(timeout) ||
        throw(ArgumentError("timeout must be finite and positive"))
    threads > 0 || throw(ArgumentError("threads must be positive"))
    isfile(joinpath(project, "Project.toml")) ||
        throw(ArgumentError("worker project does not exist"))
    cancellation.requested[] && return Dict{String, Any}("status" => "cancelled")
    return mktempdir() do directory
        input, output = joinpath(directory, "request.toml"),
        joinpath(directory, "response.toml")
        open(io -> TOML.print(io, request), input, "w")
        worker = joinpath(
            @__DIR__, testitems ? "testitem_worker.jl" :
                      advisor ? "advisor_worker.jl" :
                      diagnostic ? "diagnostic_worker.jl" : "scenario_worker.jl")
        # Controller instrumentation must not alter worker measurements or create
        # coverage/allocation files inside the fingerprinted development source.
        track = isnothing(allocation_source) ? "none" : "@" * allocation_source
        command = `$(Base.julia_cmd()) --startup-file=no --history-file=no --code-coverage=none --track-allocation=$track --threads=$threads --project=$(abspath(project)) $worker $input $output`
        Sys.iswindows() || (command = Cmd(command; detach = true))
        # A selected worker project must not silently borrow packages from the
        # controller's global environment or a custom ambient load path.
        command = addenv(command,
            "JULIA_LOAD_PATH" => join(("@", "@stdlib"), Sys.iswindows() ? ';' : ':'))
        if testitems
            command = addenv(command, "PERFCHECKER_TESTITEM_MODE" => "performance")
        end
        started = time()
        logpath = joinpath(directory, "worker.log")
        return open(logpath, "w") do log
            process = run(pipeline(command; stdout = log, stderr = log); wait = false)
            status = "complete"
            try
                while process_running(process)
                    if cancellation.requested[] || time() - started > timeout
                        status = cancellation.requested[] ? "cancelled" : "timeout"
                        _stop_scenario_worker(process)
                        break
                    end
                    sleep(0.025)
                end
                wait(process)
                flush(log)
                if status != "complete"
                    result = Dict{String, Any}("status" => status,
                        "message" => "isolated worker stopped", "elapsed_seconds" => time() -
                                                                                     started)
                    advisor && merge!(result, _advisor_worker_diagnostics(logpath))
                    return result
                elseif !success(process) || !isfile(output)
                    message = advisor ? "isolated advisor worker failed" :
                              first(read(logpath, String), 8192)
                    result = Dict{String, Any}("status" => "error", "message" => message)
                    advisor && merge!(result, _advisor_worker_diagnostics(logpath))
                    return result
                end
                result = TOML.parsefile(output)
                advisor && (result = _json_parse(result["payload_json"]))
                advisor && get(result, "status", "error") != "complete" &&
                    merge!(result, _advisor_worker_diagnostics(logpath))
                result["worker_elapsed_seconds"] = time() - started
                diagnostic && (result["log_excerpt"] = last(read(logpath, String), 16384))
                return result
            finally
                process_running(process) && _stop_scenario_worker(process)
                wait(process)
            end
        end
    end
end

function _scenario_bundle(catalog, spec, collector, raw, fingerprints)
    raw["collector"] = string(collector)
    definition_context = Dict("collector" => string(collector),
        "collector_version" => get(raw, "collector_version", string(VERSION)),
        "parameters" => spec.parameters, "repeatable" => spec.repeatable,
        "fixtures" => [fingerprints[path] for path in spec.fixtures],
        "source_sha256" => fingerprints[spec.source], "factory" => spec.factory,
        "measurement" => "operation-and-synchronization;fresh-state;evals=1/v1")
    return _scenario_bundle_from_context(catalog.root, _scenario_dict(spec), collector,
        raw, fingerprints, definition_context)
end

function _scenario_bundle_from_context(
        root, scenario, collector, raw, fingerprints, definition_context;
        suite = "shared-scenarios")
    status = get(raw, "status", "error")
    rate = get(scenario, "allocation_sample_rate", 1.0)
    collector_context = if collector === :profile_alloc && rate != 1.0
        merge(definition_context, Dict("allocation_sample_rate" => rate))
    elseif collector === :alloc
        merge(definition_context,
            Dict("measurement" => raw["allocation_scope"],
                "evaluations" => raw["requested_allocation_evaluations"]))
    else
        definition_context
    end
    fingerprint = _content_digest(collector_context)
    definitions, observations = Dict{String, Any}[], Dict{String, Any}[]
    metrics = collector === :alloc ? () :
              (("time", "julia.wall.time", "s"),
        ("bytes", "julia.alloc.bytes", "By"), ("allocs", "julia.alloc.count", "1"))
    for (field, metric, unit) in metrics
        definition = "$metric/shared-$(collector)/$fingerprint"
        push!(definitions,
            Dict("id" => definition, "metric" => metric, "unit" => unit,
                "context" => collector_context))
        for (i, sample) in enumerate(get(raw, "samples", Any[]))
            haskey(sample, field) || continue
            push!(observations,
                Dict("metric" => metric, "unit" => unit,
                    "value" => sample[field], "measurement_definition" => definition,
                    "comparison_key" => definition, "sample_index" => i,
                    "attributes" => Dict("implementation" => scenario["implementation"],
                        "collector" => string(collector))))
        end
    end
    if collector === :alloc
        definition, unit = _measurement_definition(:alloc, :bytes)
        definition *= "/$fingerprint"
        push!(definitions,
            Dict("id" => definition, "metric" => "julia.alloc.bytes",
                "unit" => unit, "context" => collector_context))
        for (index, line) in enumerate(get(raw, "allocation_lines", []))
            push!(observations,
                Dict("metric" => "julia.alloc.bytes", "unit" => unit,
                    "value" => line["bytes"], "measurement_definition" => definition,
                    "comparison_key" => "$definition/line-$(line["line"])", "sample_index" => index,
                    "aggregation" => "per_source_line", "scope" => "case_source",
                    "attributes" => Dict(
                        "collector" => "alloc", "source_file" => raw["allocation_source"],
                        "source_line" => line["line"])))
        end
    end
    diagnostics = Dict{String, Any}[]
    if haskey(raw, "allocation_profile")
        summary = raw["allocation_profile"]
        diagnostic = _allocation_profile_diagnostic(summary)
        diagnostic === nothing || push!(diagnostics, diagnostic)
        totals_fingerprint = _content_digest(definition_context)
        for (field, metric, unit) in (("total_bytes", "julia.alloc.bytes", "By"),
            ("total_allocations", "julia.alloc.count", "1"))
            definition = "$metric/shared-profile-independent-totals/$totals_fingerprint"
            context = merge(copy(definition_context),
                Dict("measurement" => summary["total_semantics"]))
            push!(definitions,
                Dict("id" => definition, "metric" => metric,
                    "unit" => unit, "context" => context))
            push!(observations,
                Dict("metric" => metric, "unit" => unit,
                    "value" => summary[field], "measurement_definition" => definition,
                    "comparison_key" => definition, "sample_index" => 1,
                    "aggregation" => "independent_operation_total", "scope" => "whole_operation",
                    "attributes" => Dict("implementation" => scenario["implementation"],
                        "collector" => string(collector), "profile_status" => summary["status"])))
        end
    end
    status == "complete" || push!(diagnostics,
        Dict("rule_id" => "scenario.$status",
            "severity" => "error", "message" => get(raw, "message", status)))
    bundle = _provider_result(Dict("schema_version" => PROVIDER_RESULT_SCHEMA,
        "suite" => suite, "case_id" => scenario["id"], "target_id" => scenario["implementation"],
        "state" => status == "complete" ? "complete" : "failed",
        "runtime" => get(raw, "runtime", Dict("language" => "julia")),
        "environment" => Dict("os" => string(Sys.KERNEL), "arch" => string(Sys.ARCH),
            "hardware_ids" => Dict("cpu" => Sys.CPU_NAME, "host" => gethostname())),
        "measurement_definitions" => definitions, "observations" => observations,
        "diagnostics" => diagnostics))
    bundle.manifest["scenario"] = scenario
    bundle.manifest["source_provenance"] = _git_provenance(root)
    bundle.manifest["input_fingerprints"] = fingerprints
    bundle.manifest["qualification"] = Dict("availability" => status,
        "correctness" => get(raw, "correctness", "not_checked"),
        "quality" => "not_checked", "performance" => "not_compared")
    bundle.manifest["scenario_evidence"] = raw
    return bundle
end

"""
    run_scenario_allocations(catalog, spec; project=catalog.root, samples=1,
                             timeout=120, threads=1, reports=nothing)

Trace allocated bytes by line in a temporary copy of the scenario's single
source file. Its factory must work when that file is copied independently.
Dependencies and fixtures stay in their resolved locations. After one warmup,
the trace covers fresh preparation, synchronized operation, correctness
verification, and cleanup, summed across `samples` complete evaluations.
This separate collector does not provide whole-operation allocation totals.
"""
function run_scenario_allocations(catalog::ScenarioCatalog, spec::ScenarioSpec;
        project::AbstractString = catalog.root, samples::Integer = 1,
        timeout::Real = 120, threads::Integer = 1, cancellation = CancellationToken(),
        reports = nothing)
    samples > 0 || throw(ArgumentError("samples must be positive"))
    before = _scenario_fingerprints(spec)
    environment = _environment_provenance(project)
    raw = mktempdir() do directory
        source = joinpath(realpath(directory), basename(spec.source))
        cp(spec.source, source)
        _sha256_file(source) == before[spec.source] || return Dict{String, Any}(
            "status" => "invalid", "message" => "scenario source changed before allocation tracking")
        scenario = _scenario_dict(spec)
        scenario["source"] = source
        request = Dict("scenario" => scenario, "collector" => "alloc", "samples" => samples)
        result = _scenario_process(request; project, timeout, cancellation, threads,
            allocation_source = source)
        if get(result, "status", "error") == "complete"
            traces = filter(
                file -> startswith(file, source * ".") && endswith(file, ".mem") &&
                            isfile(file) && !islink(file),
                readdir(dirname(source); join = true))
            if length(traces) == 1
                lines = analyze_malloc_files(traces; skip_zeros = true)
                result["allocation_lines"] = [Dict("line" => line.linenumber,
                                                  "bytes" => line.bytes)
                                              for line in lines]
            else
                result["status"] = "unavailable"
                result["message"] = "the Julia worker did not produce a unique source allocation trace"
            end
        end
        return result
    end
    if before != _scenario_fingerprints(spec) ||
       environment != _environment_provenance(project)
        raw["status"] = "invalid"
        raw["message"] = "scenario source, fixture or environment changed during execution"
    end
    raw["allocation_scope"] = "case-source-lines;prepare-operation-synchronize-verify-cleanup/v1"
    raw["allocation_source"] = spec.source
    raw["requested_allocation_evaluations"] = samples
    raw["environment_provenance"] = environment
    bundle = _scenario_bundle(catalog, spec, :alloc, raw, before)
    bundle.manifest["environment_provenance"] = [environment]
    reports === nothing ||
        write_run_bundle(bundle, joinpath(reports, bundle.manifest["run_id"]))
    return bundle
end

"""
    run_scenarios(catalog::ScenarioCatalog; project=catalog.root, samples=10,
                  timeout=120, threads=1, cancellation=CancellationToken(),
                  reports=nothing) -> Vector{RunBundle}

Execute every declared scenario/collector pair in a separate Julia worker using
the existing `project`. `samples` must be positive; `timeout` is a finite positive
per-worker wall-time budget including startup, and `threads` selects the worker's
Julia thread count. Required collector and workload packages must already be
installed in that environment. Factories prepare state outside the measurement;
the operation and optional synchronization are measured, and verification checks
the result outside that boundary.

Return one portable bundle per attempted pair, including explicit unavailable,
invalid, error, timeout or cancelled outcomes. Source, fixtures and environment
fingerprints are checked before and after a run; changed inputs invalidate its
evidence. With `reports`, write each bundle under its run ID in that directory.
Cancellation returns the attempted bundles and does not start remaining pairs.
An empty catalog returns an empty vector without launching a worker.

The worker owner stops its process and cleans its own temporary transport files.
Ordinary Julia unwinding invokes the scenario's cleanup callback; forcibly
terminating the worker cannot run arbitrary user callbacks. Keep externally owned
temporary resources recoverable independently, and inspect recorded cleanup
failures before considering cancellation complete.

```julia
catalog = load_scenario_catalog("perf/scenarios.toml")
bundles = run_scenarios(catalog; project=".", samples=20,
    timeout=120, reports="perf/results/scenarios")
all(bundle_passed, bundles) # Inspect failed or unavailable bundles individually.
```
"""
function run_scenarios(catalog::ScenarioCatalog; project::AbstractString = catalog.root,
        samples::Integer = 10, timeout::Real = 120, threads::Integer = 1,
        cancellation::CancellationToken = CancellationToken(), reports = nothing)
    bundles = RunBundle[]
    foreach_scenario_run(
        catalog; project, samples, timeout, threads, cancellation, reports) do bundle
        push!(bundles, bundle)
    end
    return bundles
end

"""
    foreach_scenario_run(f, catalog::ScenarioCatalog; kwargs...) -> Nothing

Execute the scenario/collector pairs in the same order and with the same keywords
as [`run_scenarios`](@ref). Call `f(bundle)` once per attempted pair, after writing
the bundle if `reports` is set. The callback runs synchronously and its return
value is ignored. The runner does not accumulate bundles; keep only the data
you need in the callback to bound memory to one run at a time. Callback errors
propagate and stop the run. Cancellation stops after delivering the current
bundle.
"""
function foreach_scenario_run(f, catalog::ScenarioCatalog;
        project::AbstractString = catalog.root, samples::Integer = 10,
        timeout::Real = 120, threads::Integer = 1,
        cancellation::CancellationToken = CancellationToken(), reports = nothing)
    samples > 0 || throw(ArgumentError("samples must be positive"))
    for spec in catalog.scenarios, collector in spec.collectors
        before = _scenario_fingerprints(spec)
        environment_before = _environment_provenance(project)
        request = Dict{String, Any}("scenario" => _scenario_dict(spec),
            "collector" => string(collector), "samples" => samples)
        raw = _scenario_process(request; project, timeout, cancellation, threads)
        after = _scenario_fingerprints(spec)
        if before != after
            raw["status"] = "invalid"
            raw["message"] = "scenario source or fixture changed during execution"
        end
        environment_after = _environment_provenance(project)
        raw["environment_provenance"] = environment_before
        if environment_before != environment_after
            raw["status"] = "invalid"
            raw["message"] = "worker environment or development dependency source changed during execution"
            raw["environment_after"] = environment_after
        end
        bundle = _scenario_bundle(catalog, spec, collector, raw, before)
        bundle.manifest["environment_provenance"] = [raw["environment_provenance"]]
        reports === nothing ||
            write_run_bundle(bundle, joinpath(reports, bundle.manifest["run_id"]))
        f(bundle)
        cancellation.requested[] && break
    end
    return nothing
end

function _scenario_run_record(bundle::RunBundle)
    summaries = Dict{String, Any}[]
    for metric in sort!(unique(String(o["metric"]) for o in bundle.observations))
        records = filter(o -> o["metric"] == metric, bundle.observations)
        values = Float64[o["value"] for o in records]
        isempty(values) && continue
        indices = unique(round.(
            Int, range(1, length(values); length = min(1000, length(values)))))
        push!(summaries,
            Dict("metric" => metric, "unit" => first(records)["unit"],
                "samples" => length(values), "median" => _median(values), "minimum" => minimum(values),
                "maximum" => maximum(values), "display_values" => values[indices],
                "display_truncated" => length(values) > 1000))
    end
    raw = bundle.manifest["scenario_evidence"]
    stacks = get(raw, "wall_stacks", get(raw, "cpu_stacks", []))
    profile = Dict{String, Any}("kind" => get(raw, "collector", "unknown"),
        "text" => get(raw, "profile_text", ""), "samples" => get(raw, "profile_samples", 0),
        "stacks" => first(stacks, 2000),
        "allocation_sites" => first(get(raw, "allocation_sites", []), 2000),
        "allocation_profile" => get(raw, "allocation_profile", Dict()),
        "truncated" => length(stacks) > 2000 ||
                       length(get(raw, "allocation_sites", [])) > 2000)
    return Dict{String, Any}(
        "run_id" => bundle.manifest["run_id"], "scenario" => bundle.manifest["scenario"],
        "collector" => get(bundle.manifest["scenario_evidence"], "collector", "unknown"),
        "qualification" => bundle.manifest["qualification"], "summaries" => summaries, "profile" => profile)
end

"""
    compare_scenarios(baselines::AbstractVector{RunBundle},
                      candidates::AbstractVector{RunBundle}; kwargs...) -> Dict

Join saved bundles by `(scenario id, implementation, collector)` and compare each
matched pair with [`compare_bundles`](@ref). Forward comparison keywords such as
`relative_limits`, `min_samples` and sample statistics; units and measurement
definitions must remain compatible. Duplicate identities on either side are
errors. Unmatched configurations stay `"not_tested"`, rather than being counted
as improvements or silently dropped.

Return `perfchecker-scenario-comparison/1` with a `configurations` array containing
each identity, status and matched comparison evidence. This only compares existing
evidence; it does not run workloads, install versions or change source.
"""
function compare_scenarios(baselines::AbstractVector{RunBundle},
        candidates::AbstractVector{RunBundle}; kwargs...)
    left = _scenario_index(baselines, bundle -> _scenario_key(bundle.manifest))
    right = _scenario_index(candidates, bundle -> _scenario_key(bundle.manifest))
    return _compare_scenario_indices(identity, left, right; kwargs...)
end

function _scenario_key(manifest)
    scenario = manifest["scenario"]
    return (String(scenario["id"]), String(scenario["implementation"]),
        String(get(manifest["scenario_evidence"], "collector", "unknown")))
end

function _scenario_index(entries, key)
    index = Dict{NTuple{3, String}, eltype(entries)}()
    for entry in entries
        identity = key(entry)
        identity === nothing && continue
        haskey(index, identity) && throw(ArgumentError("duplicate scenario configuration"))
        index[identity] = entry
    end
    return index
end

function _compare_scenario_indices(load_bundle, left, right; kwargs...)
    records = Dict{String, Any}[]
    for identity in sort!(collect(union(keys(left), keys(right))))
        record = Dict{String, Any}(
            "scenario" => identity[1], "implementation" => identity[2],
            "collector" => identity[3])
        if !haskey(left, identity) || !haskey(right, identity)
            record["status"] = "not_tested"
        else
            comparison = compare_bundles(
                load_bundle(left[identity]), load_bundle(right[identity]);
                kwargs...)
            record["status"] = string(comparison_verdict(comparison))
            record["comparison"] = comparison_dict(comparison)
        end
        push!(records, record)
    end
    return Dict("schema_version" => "perfchecker-scenario-comparison/1",
        "configurations" => records)
end

# Keep this projection in sync with compare_bundles and bundle_passed.
const _SCENARIO_COMPARISON_FIELDS = (
    "schema_version", "run_id", "state", "runtime", "environment",
    "environment_provenance", "scenario", "scenario_evidence")

function _scenario_comparison_manifest(path)
    manifest = Dict{String, Any}()
    # JSON 0.21 has no lazy cursor. Materialize only one manifest at a time
    # and keep the same compact projection used with JSON 1.
    if !isdefined(JSON, :lazy)
        source = _json_parsefile(path)
        for key in _SCENARIO_COMPARISON_FIELDS
            haskey(source, key) || continue
            value = source[key]
            manifest[key] = key == "scenario_evidence" ?
                            Dict("collector" => get(value, "collector", "unknown")) : value
        end
        return manifest
    end
    open(path, "r") do io
        source = JSON.lazy(Mmap.mmap(io, Vector{UInt8}))
        foreach(source) do (key, value)
            key in _SCENARIO_COMPARISON_FIELDS || return nothing
            if key == "scenario_evidence"
                evidence = Dict{String, Any}()
                foreach(value) do (field, item)
                    field == "collector" && (evidence["collector"] = JSON.parse(item))
                    return nothing
                end
                manifest["scenario_evidence"] = evidence
            else
                manifest[String(key)] = _json_parse(value)
            end
            return nothing
        end
    end
    return manifest
end

function _scenario_comparison_entry(path, require_integrity)
    root = abspath(path)
    verify_run_bundle(root; require_integrity)
    manifest = _scenario_comparison_manifest(joinpath(root, "manifest.json"))
    get(manifest, "schema_version", nothing) == RUN_BUNDLE_SCHEMA ||
        throw(ArgumentError("unsupported run bundle schema"))
    return (path = root, manifest = manifest)
end

"""
    compare_scenario_directories(baseline, candidate; require_integrity=false, kwargs...)

Compare two saved scenario bundles or report directories using the same rules
as [`compare_scenarios`](@ref). Search immediate child bundle directories,
verify bundle integrity, and load measurement records only for the pair being
compared. Raw evidence stays in the source bundles. Set `require_integrity=true`
to reject legacy bundles without integrity manifests. Accepts the same
comparison keywords as [`compare_bundles`](@ref).
"""
function compare_scenario_directories(baseline::AbstractString, candidate::AbstractString;
        require_integrity::Bool = false, kwargs...)
    function index(directory)
        entries = [_scenario_comparison_entry(path, require_integrity)
                   for path in _scenario_bundle_paths(directory)]
        entries_by_key = _scenario_index(entries,
            entry -> haskey(entry.manifest, "scenario") ? _scenario_key(entry.manifest) :
                     nothing)
        isempty(entries_by_key) && throw(ArgumentError("no shared scenario bundles found"))
        return entries_by_key
    end
    return _compare_scenario_indices(
        baseline_entry -> _read_run_bundle_records(
            baseline_entry.path, baseline_entry.manifest),
        index(baseline), index(candidate); kwargs...)
end

@testitem "Compare scenario directories" tags=[:unit, :scenario] begin
    function example_bundle(id, scenario, value; collector = "benchmark")
        metric = "julia.wall.time"
        definition = Dict{String, Any}(
            "id" => "scenario/time", "metric" => metric,
            "unit" => "ns", "preference" => "lower")
        observation = Dict{String, Any}(
            "metric" => metric, "value" => value, "unit" => "ns",
            "measurement_definition" => definition["id"], "comparison_key" => "scenario/time")
        manifest = Dict{String, Any}(
            "schema_version" => "perfchecker-run-bundle/1", "run_id" => id,
            "state" => "complete", "scenario" => Dict(
                "id" => scenario, "implementation" => "native"),
            "scenario_evidence" => Dict(
                "collector" => collector,
                "allocation_profile" => [Dict(
                    "collector" => "nested", "stack" => ["large proof"])],
                "profile_text" => "quoted collector \"ignored\"\n"),
            "environment" => Dict("os" => "test"), "runtime" => Dict("threads" => 1))
        return RunBundle(manifest, [definition], [observation],
            Dict{String, Any}[], Dict{String, Any}[])
    end

    mktempdir() do directory
        left = example_bundle("baseline", "case", 10)
        right = example_bundle("candidate", "case", 12)
        unmatched = example_bundle("unmatched", "case", 12; collector = "profile_alloc")
        baseline = joinpath(directory, "baseline")
        candidate = joinpath(directory, "candidate")
        left_path = write_run_bundle(left, joinpath(baseline, "first"))
        right_path = write_run_bundle(right, joinpath(candidate, "second"))
        unmatched_path = write_run_bundle(unmatched, joinpath(candidate, "unmatched"))
        limits = Dict("julia.wall.time" => 0.1)
        expected = compare_scenarios([left], [right, unmatched]; relative_limits = limits)
        @test compare_scenario_directories(baseline, candidate;
            require_integrity = true, relative_limits = limits) == expected
        @test compare_scenario_directories(left_path, right_path; min_samples = 2) ==
              compare_scenarios([left], [right]; min_samples = 2)
        @test only(filter(row -> row["collector"] == "benchmark",
            expected["configurations"]))["status"] == "regressed"
        @test only(filter(row -> row["collector"] == "profile_alloc",
            expected["configurations"]))["status"] == "not_tested"

        open(joinpath(unmatched_path, "manifest.json"), "a") do io
            print(io, " ")
        end
        @test_throws ArgumentError compare_scenario_directories(baseline, candidate)
        rm(joinpath(unmatched_path, "integrity.json"))
        @test_throws ArgumentError compare_scenario_directories(baseline, candidate;
            require_integrity = true)
        @test compare_scenario_directories(baseline, candidate; relative_limits = limits) ==
              expected

        write_run_bundle(right, joinpath(candidate, "duplicate"))
        @test_throws ArgumentError compare_scenario_directories(baseline, candidate)
        @test_throws ArgumentError compare_scenario_directories(directory, candidate)
    end
end

@testitem "Visit scenario bundles without accumulating them" tags=[:unit, :scenario] begin
    mktempdir() do directory
        project = dirname(Base.active_project())
        empty_catalog = ScenarioCatalog(directory, ScenarioSpec[])
        @test foreach_scenario_run(_ -> error("unexpected bundle"), empty_catalog;
            project, threads = 1) === nothing
        @test_throws ArgumentError foreach_scenario_run(
            identity, empty_catalog; samples = 0)

        source = joinpath(directory, "cases.jl")
        write(source,
            "make_case(p) = (prepare=()->1, operation=identity, verify=(x,r)->x==r)\n")
        catalog = ScenarioCatalog(directory,
            [ScenarioSpec("first"; source, collectors = [:profile, :profile_alloc])])
        token = CancellationToken()
        reports = joinpath(directory, "reports")
        visited = String[]
        result = foreach_scenario_run(catalog; project, threads = 1, samples = 1,
            timeout = 30, cancellation = token, reports) do bundle
            @test bundle_passed(bundle)
            path = joinpath(reports, bundle.manifest["run_id"])
            @test verify_run_bundle(path; require_integrity = true)["verified"]
            push!(visited, bundle.manifest["scenario_evidence"]["collector"])
            cancel!(token)
        end
        @test result === nothing
        @test visited == ["profile"]
        @test length(readdir(reports)) == 1

        # A pre-cancelled run exercises delivery of a non-success without a worker.
        historical = run_scenarios(catalog; project, threads = 1, cancellation = token)
        @test historical isa Vector{RunBundle}
        @test only(historical).manifest["qualification"]["availability"] == "cancelled"
        @test only(historical).manifest["scenario_evidence"]["collector"] == "profile"
        @test_throws ErrorException foreach_scenario_run(catalog;
            project, threads = 1, cancellation = token) do _
            error("callback failed")
        end
    end
end

@testitem "Scenario wall profile preserves the lifecycle and saved stacks" tags=[
    :unit, :scenario] begin
    mktempdir() do directory
        source = joinpath(directory, "cases.jl")
        log = joinpath(directory, "cleanup.log")
        write(source, """
            function make_case(parameters)
                path = parameters["log"]
                return (
                    prepare = () -> Ref(:prepared),
                    operation = state -> begin
                        @assert state[] === :prepared
                        sleep(0.15)
                        state[] = :ran
                        return 42
                    end,
                    synchronize = (state, result) -> begin
                        @assert state[] === :ran && result == 42
                        state[] = :synchronized
                    end,
                    verify = (state, result) -> begin
                        state[] === :synchronized && result == 42 || return false
                        state[] = :verified
                        return true
                    end,
                    cleanup = state -> begin
                        @assert state[] === :verified
                        open(io -> println(io, "clean"), path, "a")
                    end)
            end
            """)
        spec = ScenarioSpec("waiting"; source, parameters = Dict("log" => log),
            collectors = [:wall_profile])
        catalog = ScenarioCatalog(directory, [spec])
        reports = joinpath(directory, "reports")
        bundle = only(run_scenarios(catalog; project = dirname(Base.active_project()),
            samples = 1, threads = 1, timeout = 30, reports))
        @test bundle.manifest["scenario_evidence"]["collector"] == "wall_profile"
        if VERSION < v"1.12"
            @test bundle.manifest["qualification"]["availability"] == "unavailable"
            @test !isfile(log)
        else
            @test bundle_passed(bundle)
            @test readlines(log) == ["clean", "clean"]
            path = joinpath(reports, bundle.manifest["run_id"])
            @test verify_run_bundle(path; require_integrity = true)["verified"]
            replay = only(read_scenario_runs(reports))
            raw = replay.manifest["scenario_evidence"]
            @test raw["profile_samples"] > 0
            @test !haskey(raw, "cpu_stacks")
            @test length(PerfChecker._scenario_run_record(replay)["profile"]["stacks"]) > 0
            folded = write_folded_profile(replay, joinpath(directory, "wall.folded");
                metric = "julia.wall.samples")
            @test filesize(folded) > 0
        end
    end
end

@testitem "Scenario line allocations preserve the oracle and source scope" tags=[
    :unit, :scenario] begin
    mktempdir() do directory
        source = joinpath(directory, "cases.jl")
        write(source,
            """
  Base.@noinline function allocate(n)
      values = Vector{Any}(undef, n)
      for i in eachindex(values)
          values[i] = Ref(i)
      end
      return values
  end
  make_case(p) = (
      prepare = () -> 128,
      operation = allocate,
      verify = (n, values) -> p["accept"] && length(values) == n && last(values)[] == n)
  """)
        good = ScenarioSpec("allocated"; source, parameters = Dict("accept" => true))
        bad = ScenarioSpec("rejected"; source, parameters = Dict("accept" => false))
        catalog = ScenarioCatalog(directory, [good, bad])
        project = dirname(Base.active_project())
        reports = joinpath(directory, "reports")
        before = read(source)
        result = run_scenario_allocations(catalog, good; project, samples = 2, reports)
        @test bundle_passed(result)
        @test result.manifest["scenario_evidence"]["allocation_evaluations"] == 2
        @test verify_run_bundle(joinpath(reports, result.manifest["run_id"]);
            require_integrity = true)["verified"]
        @test !isempty(result.observations)
        @test all(result.observations) do row
            row["metric"] == "julia.alloc.bytes" &&
                row["aggregation"] == "per_source_line" &&
                row["scope"] == "case_source" && row["attributes"]["source_file"] == source
        end
        rejected = run_scenario_allocations(catalog, bad; project)
        @test rejected.manifest["qualification"]["correctness"] == "failed"
        @test isempty(rejected.observations)
        @test read(source) == before
        @test !any(path -> endswith(path, ".mem"), readdir(directory))
    end
end

@testitem "Scenario allocation sampling preserves independent totals" tags=[
    :unit, :scenario] begin
    mktempdir() do directory
        project = dirname(Base.active_project())
        source = joinpath(directory, "cases.jl")
        write(source,
            "make_case(p) = (prepare=()->8, operation=n->zeros(Int, n), verify=(n,r)->length(r)==n)\n")
        for bad in (0, -0.5, 1.5, NaN, Inf, true, "0.5")
            @test_throws ArgumentError ScenarioSpec("case"; source,
                collectors = [:profile_alloc], allocation_sample_rate = bad)
        end
        @test_throws ArgumentError ScenarioSpec("case"; source,
            collectors = [:profile], allocation_sample_rate = 0.02)

        ordinary = ScenarioSpec("case"; source, collectors = [:profile_alloc])
        sampled = ScenarioSpec("case"; source, collectors = [:profile_alloc],
            allocation_sample_rate = 0.02)
        @test ordinary.allocation_sample_rate == 1.0
        @test !haskey(PerfChecker._scenario_dict(ordinary), "allocation_sample_rate")
        catalog_path = joinpath(directory, "scenarios.toml")
        open(catalog_path, "w") do io
            PerfChecker.TOML.print(io,
                scenario_catalog_dict(ScenarioCatalog(directory, [sampled])))
        end
        @test only(load_scenario_catalog(catalog_path).scenarios).allocation_sample_rate ==
              0.02

        function measure(spec)
            only(run_scenarios(ScenarioCatalog(directory, [spec]);
                project, samples = 1, threads = 1, timeout = 30))
        end
        full, partial = measure(ordinary), measure(sampled)
        @test bundle_passed(full)
        @test bundle_passed(partial)
        full_summary = full.manifest["scenario_evidence"]["allocation_profile"]
        partial_summary = partial.manifest["scenario_evidence"]["allocation_profile"]
        @test full_summary["sample_rate"] == 1.0
        @test partial_summary["sample_rate"] == 0.02
        @test partial.manifest["scenario"]["allocation_sample_rate"] == 0.02
        @test first(partial.measurement_definitions)["context"]["allocation_sample_rate"] ==
              0.02
        @test first(partial.measurement_definitions)["id"] !=
              first(full.measurement_definitions)["id"]
        @test partial_summary["total_bytes"] == full_summary["total_bytes"] > 0
        @test partial_summary["total_allocations"] == full_summary["total_allocations"] > 0
        @test [o["measurement_definition"] for o in partial.observations] ==
              [o["measurement_definition"] for o in full.observations]
    end
end
