const RUN_BUNDLE_SCHEMA = "perfchecker-run-bundle/1"
const PROVIDER_RESULT_SCHEMA = "perfchecker-provider-result/1"
const BUNDLE_INTEGRITY_SCHEMA = "perfchecker-bundle-integrity/1"
const _BUNDLE_DOCUMENTS = ("manifest.json", "measurement-definitions.json",
    "observations.jsonl", "diagnostics.jsonl", "artifacts.json")

"""
    RunBundle(manifest, measurement_definitions, observations, diagnostics, artifacts)

In-memory portable evidence: a string-keyed manifest and vectors of dictionaries
for measurement definitions, observations, diagnostics and artifact descriptors.
Construction stores supplied records without validating their schema or loading
artifact bytes. Use [`read_run_bundle`](@ref) for saved bundles or
[`read_provider_result`](@ref) for validated external results.
[`bundle_passed`](@ref) checks execution; comparison APIs decide regressions.
"""
struct RunBundle
    manifest::Dict{String, Any}
    measurement_definitions::Vector{Dict{String, Any}}
    observations::Vector{Dict{String, Any}}
    diagnostics::Vector{Dict{String, Any}}
    artifacts::Vector{Dict{String, Any}}
end

"""
    ExternalCommandSpec(id::Symbol, language, command; directory=pwd(),
                        environment=Dict{String,String}(), timeout_seconds=300)

Describe an external provider invoked without a shell by
[`run_external_command`](@ref). `command` is a nonempty vector of executable
and arguments; `directory` must exist and is normalized to an absolute path.
Environment keys/values are converted to strings and added to inherited values.
The positive timeout is in seconds. Invalid commands, directories and nonpositive
timeouts raise `ArgumentError`; construction does not start a process.
The provider must write `perfchecker-provider-result/1` JSON to the runtime's
`PERFCHECKER_OUTPUT` path. Language is descriptive metadata, not executable selection.
"""
struct ExternalCommandSpec
    id::Symbol
    language::String
    command::Vector{String}
    directory::String
    environment::Dict{String, String}
    timeout_seconds::Float64
end

function ExternalCommandSpec(id::Symbol, language::AbstractString,
        command::AbstractVector{<:AbstractString}; directory::AbstractString = pwd(),
        environment::AbstractDict = Dict{String, String}(), timeout_seconds::Real = 300)
    isempty(command) && throw(ArgumentError("an external provider command cannot be empty"))
    root = abspath(String(directory))
    isdir(root) || throw(ArgumentError("provider directory does not exist: $root"))
    timeout_seconds > 0 || throw(ArgumentError("provider timeout must be positive"))
    variables = Dict{String, String}(String(key) => String(value)
    for (key, value) in pairs(environment))
    return ExternalCommandSpec(id, String(language), String.(command), root, variables,
        Float64(timeout_seconds))
end

"""
    external_command_dict(spec::ExternalCommandSpec)

Return provider identity, language, command arguments, directory, sorted
environment **names** and timeout. Environment values are deliberately omitted;
command arguments can still contain caller-supplied sensitive text. This
representation describes configuration without executing or writing it.
"""
function external_command_dict(spec::ExternalCommandSpec)
    return Dict{String, Any}(
        "id" => string(spec.id),
        "language" => spec.language,
        "command" => spec.command,
        "directory" => spec.directory,
        "environment_keys" => sort!(collect(keys(spec.environment))),
        "timeout_seconds" => spec.timeout_seconds)
end

function _canonical_json(io::IO, value)
    if value === nothing || value isa Bool || value isa AbstractString
        print(io, JSON.json(value))
    elseif value isa Symbol || value isa VersionNumber || value isa UUID
        print(io, JSON.json(string(value)))
    elseif value isa Integer
        if abs(big(value)) <= big(2)^53 - 1
            print(io, value)
        else
            print(io, JSON.json(string(value)))
        end
    elseif value isa AbstractFloat
        isfinite(value) || throw(ArgumentError("canonical JSON does not permit NaN or Inf"))
        print(io, JSON.json(value))
    elseif value isa Real
        _canonical_json(io, Float64(value))
    elseif value isa AbstractDict
        print(io, '{')
        entries = sort!(collect(pairs(value)); by = pair -> string(first(pair)))
        for (index, pair) in enumerate(entries)
            index == 1 || print(io, ',')
            print(io, JSON.json(string(first(pair))), ':')
            _canonical_json(io, last(pair))
        end
        print(io, '}')
    elseif value isa NamedTuple
        _canonical_json(io,
            Dict(string(key) => getproperty(value, key)
            for key in propertynames(value)))
    elseif value isa Tuple || value isa AbstractVector || value isa Set
        print(io, '[')
        for (index, item) in enumerate(value)
            index == 1 || print(io, ',')
            _canonical_json(io, item)
        end
        print(io, ']')
    else
        _canonical_json(io, string(value))
    end
    return io
end

function _canonical_json(value)
    io = IOBuffer()
    _canonical_json(io, value)
    return String(take!(io))
end

_content_digest(value) = bytes2hex(SHA.sha256(codeunits(_canonical_json(value))))

function _write_json(path::AbstractString, value; canonical::Bool = false)
    open(path, "w") do io
        canonical ? _canonical_json(io, value) : JSON.print(io, value, 2)
        println(io)
    end
    return String(path)
end

function _write_jsonl(path::AbstractString, records)
    open(path, "w") do io
        for record in records
            _canonical_json(io, record)
            println(io)
        end
    end
    return String(path)
end

function _read_jsonl(path::AbstractString)
    isfile(path) || return Dict{String, Any}[]
    records = Dict{String, Any}[]
    for line in eachline(path)
        isempty(strip(line)) || push!(records, _json_parse(line))
    end
    return records
end

function _file_digest(path::AbstractString)
    return open(path, "r") do io
        bytes2hex(SHA.sha256(io))
    end
end

function _bundle_integrity(root::AbstractString)
    files = [Dict{String, Any}(
                 "path" => name,
                 "sha256" => _file_digest(joinpath(root, name)),
                 "bytes" => filesize(joinpath(root, name)))
             for name in _BUNDLE_DOCUMENTS]
    return Dict{String, Any}(
        "schema_version" => BUNDLE_INTEGRITY_SCHEMA,
        "algorithm" => "sha256",
        "files" => files)
end

"""
    verify_run_bundle(directory; require_integrity=false)

Check `integrity.json` against all five protocol documents: manifest,
measurement definitions, observations, diagnostics and artifact descriptors.
Require SHA-256 algorithm, exactly one record per permitted filename, matching
byte lengths and digests. Return `status="verified"`, `verified=true` and names
on success. Artifact payload files under `artifacts/` are outside this digest set.

Without an integrity manifest, return `legacy_unverified` unless
`require_integrity=true`. Missing directories, malformed manifests, unexpected
paths or size/digest mismatches raise `ArgumentError`. This establishes byte
integrity, not workload correctness, provenance authenticity or schema validity
of every observation. No files are changed.
"""
function verify_run_bundle(directory::AbstractString; require_integrity::Bool = false)
    root = abspath(String(directory))
    isdir(root) || throw(ArgumentError("bundle directory does not exist: $root"))
    integrity_path = joinpath(root, "integrity.json")
    if !isfile(integrity_path)
        require_integrity && throw(ArgumentError(
            "bundle has no integrity manifest: $root"))
        return Dict{String, Any}(
            "schema_version" => BUNDLE_INTEGRITY_SCHEMA,
            "status" => "legacy_unverified",
            "verified" => false,
            "files" => String[])
    end
    payload = _json_parsefile(integrity_path)
    get(payload, "schema_version", nothing) == BUNDLE_INTEGRITY_SCHEMA ||
        throw(ArgumentError("unsupported bundle integrity schema"))
    get(payload, "algorithm", nothing) == "sha256" ||
        throw(ArgumentError("unsupported bundle integrity algorithm"))
    records = get(payload, "files", nothing)
    records isa AbstractVector || throw(ArgumentError("invalid integrity file list"))
    found = Set{String}()
    for record in records
        record isa AbstractDict || throw(ArgumentError("invalid integrity record"))
        name = String(get(record, "path", ""))
        name in _BUNDLE_DOCUMENTS || throw(ArgumentError(
            "integrity manifest references an unexpected path: $name"))
        name in found && throw(ArgumentError("duplicate integrity record: $name"))
        push!(found, name)
        path = joinpath(root, name)
        isfile(path) || throw(ArgumentError("bundle document is missing: $name"))
        filesize(path) == Int(get(record, "bytes", -1)) || throw(ArgumentError(
            "bundle document size mismatch: $name"))
        _file_digest(path) == String(get(record, "sha256", "")) ||
            throw(ArgumentError("bundle document digest mismatch: $name"))
    end
    found == Set(_BUNDLE_DOCUMENTS) || throw(ArgumentError(
        "integrity manifest does not cover every protocol document"))
    return Dict{String, Any}(
        "schema_version" => BUNDLE_INTEGRITY_SCHEMA,
        "status" => "verified",
        "verified" => true,
        "files" => sort!(collect(found)))
end

function _measurement_definition(backend::Symbol, column::Symbol)
    if backend === :benchmark
        column === :times && return ("julia.wall.time/benchmarktools-v1", "ns")
        column === :gctimes && return ("julia.gc.time/benchmarktools-v1", "ns")
        column in (:bytes_or_memory, :memory) &&
            return ("julia.alloc.bytes/benchmarktools-v1", "By")
        column === :allocs && return ("julia.alloc.count/benchmarktools-v1", "1")
    elseif backend === :chairmark
        column === :times && return ("julia.wall.time/chairmarks-v1", "s")
        column === :gctimes && return ("julia.gc.fraction/chairmarks-v1", "1")
        column in (:bytes_or_memory, :bytes) &&
            return ("julia.alloc.bytes/chairmarks-v1", "By")
        column === :allocs && return ("julia.alloc.count/chairmarks-v1", "1")
    elseif backend === :alloc
        column === :bytes && return ("julia.alloc.bytes/line-tracking-v1", "By")
        column === :percentage &&
            return ("julia.alloc.fraction/line-tracking-v1", "%")
    elseif backend === :profile_alloc
        column === :bytes && return ("julia.alloc.bytes/profile-allocs-v1", "By")
        column === :allocs && return ("julia.alloc.count/profile-allocs-v1", "1")
    elseif backend === :profile
        column === :samples && return ("julia.cpu.samples/profile-v1", "1")
    elseif backend === :wall_profile
        column === :samples && return ("julia.wall.samples/profile-walltime-v1", "1")
    elseif backend === :network
        column === :bytes_sent && return ("network.io.sent/network-explicit-v1", "By")
        column === :bytes_received &&
            return ("network.io.received/network-explicit-v1", "By")
        column === :operations && return ("network.operations/network-explicit-v1", "1")
        column === :seconds && return ("julia.wall.time/network-explicit-v1", "s")
        column === :throughput_bytes_per_second &&
            return ("network.throughput/network-explicit-v1", "By/s")
        column === :operations_per_second &&
            return ("network.operations.rate/network-explicit-v1", "1/s")
        column === :packets_sent &&
            return ("network.packets.sent/network-explicit-v1", "1")
        column === :packets_received &&
            return ("network.packets.received/network-explicit-v1", "1")
        column === :connections &&
            return ("network.connections/network-explicit-v1", "1")
        column === :retransmissions &&
            return ("network.retransmissions/network-explicit-v1", "1")
    elseif backend in (:network_interface, :network_isolated)
        collector = backend === :network_isolated ? "isolated-interface-v1" :
                    "interface-delta-v1"
        column === :bytes_sent &&
            return ("network.io.sent/$collector", "By")
        column === :bytes_received &&
            return ("network.io.received/$collector", "By")
        column === :packets_sent &&
            return ("network.packets.sent/$collector", "1")
        column === :packets_received &&
            return ("network.packets.received/$collector", "1")
        column === :discarded_sent &&
            return ("network.packets.discarded.sent/$collector", "1")
        column === :discarded_received &&
            return ("network.packets.discarded.received/$collector", "1")
        column === :seconds &&
            return ("network.capture.window/$collector", "s")
        column === :workload_seconds &&
            return ("process.wall.time/$collector", "s")
    end
    return nothing
end

function _metric_name(definition_id::AbstractString)
    return first(split(String(definition_id), '/'))
end

function _definition_dict(id::String, unit::String, backend::Symbol)
    return Dict{String, Any}(
        "id" => id,
        "metric" => _metric_name(id),
        "unit" => unit,
        "collector" => string(backend),
        "sample_semantics" => "one backend sample",
        "preference" => occursin("throughput", id) || occursin(".rate/", id) ?
                        "higher" : "lower",
        "warmup_policy" => backend in (:alloc, :profile_alloc, :profile,
            :wall_profile, :network, :network_isolated) ?
                           "explicit feature setup" : "collector controlled",
        "includes_compilation" => false,
        "includes_children" => backend === :network_isolated,
        "attribution_scope" => backend === :network_isolated ?
                               "isolated_worker_group" :
                               backend === :network_interface ? "host_interface" :
                               backend === :network ? "workload" : "current_process",
        "version" => 1)
end

function _metric_columns(backend::Symbol, names)
    candidates = if backend === :benchmark
        (:times, :gctimes, :memory, :allocs)
    elseif backend === :chairmark
        (:times, :gctimes, :bytes, :allocs)
    elseif backend === :alloc
        (:bytes, :percentage)
    elseif backend === :profile_alloc
        (:bytes, :allocs)
    elseif backend === :profile
        (:samples,)
    elseif backend === :wall_profile
        (:samples,)
    elseif backend === :network
        (:bytes_sent, :bytes_received, :operations, :seconds,
            :throughput_bytes_per_second, :operations_per_second,
            :packets_sent, :packets_received, :connections, :retransmissions)
    elseif backend in (:network_interface, :network_isolated)
        (:bytes_sent, :bytes_received, :packets_sent, :packets_received,
            :discarded_sent, :discarded_received, :seconds, :workload_seconds)
    else
        Tuple(names)
    end
    return [name
            for name in candidates
            if name in names && _measurement_definition(backend, name) !== nothing]
end

const _RESOURCE_METRIC_DEFINITIONS = Dict{Symbol, Tuple{String, String}}(
    :collector_seconds => ("process.collector.wall_time/v1", "seconds"),
    :rss_before_bytes => ("process.rss.before/v1", "bytes"),
    :rss_after_bytes => ("process.rss.after/v1", "bytes"),
    :rss_delta_bytes => ("process.rss.delta/v1", "bytes"),
    :peak_rss_before_bytes => ("process.rss.peak_lifetime_before/v1", "bytes"),
    :peak_rss_after_bytes => ("process.rss.peak_lifetime_after/v1", "bytes"),
    :new_peak_rss_bytes => ("process.rss.new_lifetime_peak/v1", "bytes"),
    :private_before_bytes => ("process.private.before/v1", "bytes"),
    :private_after_bytes => ("process.private.after/v1", "bytes"),
    :private_delta_bytes => ("process.private.delta/v1", "bytes"),
    :external_live_before_bytes => ("external.live.before/v1", "bytes"),
    :external_live_after_bytes => ("external.live.after/v1", "bytes"),
    :external_live_delta_bytes => ("external.live.delta/v1", "bytes"),
    :external_reserved_before_bytes => ("external.reserved.before/v1", "bytes"),
    :external_reserved_after_bytes => ("external.reserved.after/v1", "bytes"),
    :external_reserved_delta_bytes => ("external.reserved.delta/v1", "bytes"),
    :external_allocated_delta_bytes => ("external.allocated.delta/v1", "bytes"),
    :external_freed_delta_bytes => ("external.freed.delta/v1", "bytes"))

function _resource_definition_dict(id::String, unit::String)
    definition = _definition_dict(id, unit, :process_resources)
    definition["sample_semantics"] = "one envelope around a backend collection"
    definition["warmup_policy"] = "backend controlled; feature setup excluded"
    definition["includes_compilation"] = true
    definition["attribution_scope"] = "isolated_worker_process"
    return definition
end

function _append_resource_records!(definitions, observations, diagnostics,
        envelope::ResourceEnvelope, run_id::String, attempt_id::String,
        case_id::String, target_id::String, planned::PlannedFeatureRun)
    process_status = envelope.process_before.status === :observed &&
                     envelope.process_after.status === :observed
    if !process_status
        message = join(
            filter(!isempty,
                [envelope.process_before.message, envelope.process_after.message]),
            "; ")
        push!(diagnostics,
            Dict{String, Any}(
                "record_type" => "diagnostic", "run_id" => run_id,
                "attempt_id" => attempt_id, "case_id" => case_id,
                "target_id" => target_id, "rule_id" => "resource.process.unavailable",
                "severity" => "info", "message" => message,
                "fingerprint" => _content_digest(("resource.process.unavailable",
                    case_id, target_id, message)),
                "evidence" => resource_envelope_dict(envelope)))
    end
    external_status = envelope.external_before.status === :observed &&
                      envelope.external_after.status === :observed
    if envelope.external_requested && !external_status
        message = join(
            filter(!isempty,
                [envelope.external_before.message, envelope.external_after.message]),
            "; ")
        push!(diagnostics,
            Dict{String, Any}(
                "record_type" => "diagnostic", "run_id" => run_id,
                "attempt_id" => attempt_id, "case_id" => case_id,
                "target_id" => target_id, "rule_id" => "resource.external.unavailable",
                "severity" => "info", "message" => message,
                "fingerprint" => _content_digest(("resource.external.unavailable",
                    case_id, target_id, message)),
                "evidence" => resource_envelope_dict(envelope)))
    end
    attributes = Dict{String, Any}(
        "package" => planned.package_suite.package,
        "feature" => string(planned.feature.id),
        "workload" => string(workload_id(planned)),
        "version" => planned.target.label,
        "target_kind" => string(planned.target.kind),
        "backend" => string(planned.feature.backend),
        "process_provider" => envelope.process_after.provider,
        "external_provider" => envelope.external_after.provider,
        "peak_semantics" => "process lifetime high-water mark")
    for (metric, value) in resource_envelope_metrics(envelope)
        value === nothing && continue
        definition_id, unit = _RESOURCE_METRIC_DEFINITIONS[metric]
        definitions[definition_id] = _resource_definition_dict(definition_id, unit)
        push!(observations,
            Dict{String, Any}(
                "record_type" => "observation", "run_id" => run_id,
                "attempt_id" => attempt_id, "case_id" => case_id,
                "target_id" => target_id, "metric" => _metric_name(definition_id),
                "value" => value, "unit" => unit,
                "aggregation" => "collector_envelope", "sample_index" => 1,
                "scope" => "isolated_worker_process", "attributes" => attributes,
                "measurement_definition" => definition_id,
                "comparison_key" => "$(planned.comparison_key)::$definition_id"))
    end
    return nothing
end

function _allocation_profile_diagnostic(summary)
    get(summary, "status", "complete") == "complete" && return nothing
    Dict{String, Any}("rule_id" => "allocation.profile.$(summary["status"])",
        "severity" => summary["status"] == "zero_allocations" ? "info" : "warning",
        "message" => summary["message"], "evidence" => summary)
end

function _append_allocation_profile_records!(definitions, observations, diagnostics,
        summary, policy, common, comparison_key)
    diagnostic = _allocation_profile_diagnostic(summary)
    diagnostic === nothing || push!(diagnostics,
        merge(copy(common), diagnostic,
            Dict("record_type" => "diagnostic",
                "fingerprint" => _content_digest(diagnostic))))
    for (field, metric, unit) in (("total_bytes", "julia.alloc.bytes", "By"),
        ("total_allocations", "julia.alloc.count", "1"))
        id = "$metric/profile-independent-totals-v1/$policy"
        definition = _definition_dict(id, unit, :profile_alloc)
        definition["sample_semantics"] = "one independent operation evaluation per metric; bytes and count measured separately"
        definition["attribution_scope"] = "whole_operation"
        definitions[id] = definition
        push!(observations,
            merge(copy(common),
                Dict{String, Any}(
                    "record_type" => "observation", "metric" => metric, "unit" => unit,
                    "value" => summary[field], "aggregation" => "independent_operation_total",
                    "sample_index" => 1, "scope" => "whole_operation",
                    "measurement_definition" => id, "comparison_key" => "$comparison_key::$id",
                    "attributes" => Dict("profile_status" => summary["status"],
                        "measurement_state_policy" => policy,
                        "total_semantics" => summary["total_semantics"]))))
    end
    nothing
end

function _result_protocol_records(result::SoftwareSuiteResult, run_id::String,
        attempt_id::String)
    definitions = Dict{String, Dict{String, Any}}()
    observations = Dict{String, Any}[]
    diagnostics = Dict{String, Any}[]
    for run in result.runs
        planned = run.planned
        case_id = "$(planned.suite)/$(planned.package_suite.id)/$(planned.feature.id)"
        target_id = planned.target.label
        if run.status !== :pass
            rule = run.status === :unavailable ? "feature.unavailable" :
                   run.status === :blocked ? "feature.capability_blocked" :
                   run.status === :invalid ? "feature.correctness_failed" :
                   "feature.failed"
            severity = run.status === :unavailable ? "info" : "error"
            push!(diagnostics,
                Dict{String, Any}(
                    "record_type" => "diagnostic",
                    "run_id" => run_id,
                    "attempt_id" => attempt_id,
                    "case_id" => case_id,
                    "target_id" => target_id,
                    "rule_id" => rule,
                    "severity" => severity,
                    "message" => run.message,
                    "fingerprint" => _content_digest((rule, case_id, run.message)),
                    "evidence" => Dict("status" => string(run.status),
                        "qualification" => run.qualification)))
            continue
        end
        run.result isa CheckerResult || continue
        backend = planned.feature.backend
        for (table_index, table) in enumerate(run.result.tables)
            qualification = table_index <= length(run.result.qualifications) ?
                            run.result.qualifications[table_index] : Dict()
            actual_policy = get(qualification, "measurement_state_policy", "reuse")
            if haskey(qualification, "allocation_profile")
                _append_allocation_profile_records!(definitions, observations, diagnostics,
                    qualification["allocation_profile"], actual_policy,
                    Dict("run_id" => run_id, "attempt_id" => attempt_id,
                        "case_id" => case_id, "target_id" => target_id),
                    planned.comparison_key)
            end
            names = propertynames(table)
            columns = _metric_columns(backend, names)
            for column in columns
                definition_id, unit = _measurement_definition(backend, column)
                if backend in (
                    :benchmark, :chairmark, :profile, :wall_profile, :profile_alloc) &&
                   actual_policy == "fresh"
                    definition_id *= "/fresh-state-evals1-v1"
                end
                definitions[definition_id] = _definition_dict(definition_id, unit, backend)
                values = getproperty(table, column)
                for (sample_index, value) in enumerate(values)
                    value isa Number || continue
                    value isa AbstractFloat && !isfinite(value) && continue
                    attributes = Dict{String, Any}(
                        "package" => planned.package_suite.package,
                        "feature" => string(planned.feature.id),
                        "workload" => string(workload_id(planned)),
                        "version" => planned.target.label,
                        "target_kind" => string(planned.target.kind),
                        "table_index" => table_index)
                    if backend in (:alloc, :profile_alloc, :profile, :wall_profile)
                        :filename in names &&
                            (attributes["source_file"] = getproperty(table, :filename)[sample_index])
                        :line in names &&
                            (attributes["source_line"] = getproperty(table, :line)[sample_index])
                        :stack in names &&
                            (attributes["stack"] = getproperty(table, :stack)[sample_index])
                        for field in (:runtime_dispatch, :gc_event, :inference_status,
                            :inferred_return_type)
                            field in names || continue
                            attributes[string(field)] = getproperty(table, field)[sample_index]
                        end
                    elseif backend in (:network, :network_interface, :network_isolated)
                        for field in (:capture_layer, :attribution_scope, :interface,
                            :latency_context)
                            field in names || continue
                            attributes[string(field)] = getproperty(table, field)[sample_index]
                        end
                    end
                    push!(observations,
                        Dict{String, Any}(
                            "record_type" => "observation",
                            "run_id" => run_id,
                            "attempt_id" => attempt_id,
                            "case_id" => case_id,
                            "target_id" => target_id,
                            "metric" => _metric_name(definition_id),
                            "value" => value,
                            "unit" => unit,
                            "aggregation" => "sample",
                            "sample_index" => sample_index,
                            "scope" => backend === :network_isolated ?
                                       "isolated_worker_group" :
                                       backend === :network_interface ? "host_interface" :
                                       "workload",
                            "attributes" => attributes,
                            "measurement_definition" => definition_id,
                            "comparison_key" => "$(planned.comparison_key)::$definition_id"))
                end
            end
        end
        for envelope in run.result.resource_envelopes
            envelope === nothing && continue
            _append_resource_records!(definitions, observations, diagnostics,
                envelope, run_id, attempt_id, case_id, target_id, planned)
        end
    end
    return sort!(collect(values(definitions)); by = definition -> definition["id"]),
    observations, diagnostics
end

function _suite_run_bundle(result::SoftwareSuiteResult; run_id = uuid4(),
        attempt_id = uuid4(), evidence::AbstractString = "fresh")
    logical_id = string(run_id)
    physical_id = string(attempt_id)
    definitions, observations, diagnostics = _result_protocol_records(
        result, logical_id, physical_id)
    qualifications = [Dict{String, Any}(
                          "case_id" => "$(run.planned.suite)/$(run.planned.package_suite.id)/$(run.planned.feature.id)",
                          "target_id" => run.planned.target.label,
                          "evidence" => run.qualification)
                      for run in result.runs]
    function unique_provenance(key)
        records = Dict{String, Any}()
        for run in result.runs
            haskey(run.qualification, key) || continue
            record = run.qualification[key]
            records[_content_digest(record)] = record
        end
        return [records[id] for id in sort!(collect(keys(records)))]
    end
    source_provenance = unique_provenance("source_provenance")
    environment_provenance = unique_provenance("environment_provenance")
    hardware = Dict{String, Any}[]
    for run in result.runs
        run.result isa CheckerResult || continue
        run.result.hwinfo === nothing && continue
        info = run.result.hwinfo
        record = Dict{String, Any}(
            "id" => hardware_id(info),
            "cpu_name" => info.machine,
            "word_size" => info.word,
            "simd_bytes" => info.simdbytes,
            "physical_cores" => info.corecount[1],
            "logical_threads" => info.corecount[2],
            "threads_per_core" => info.corecount[3])
        any(existing -> existing["id"] == record["id"], hardware) ||
            push!(hardware, record)
    end
    warnings = String[]
    isempty(source_provenance) && push!(warnings,
        "source provenance was not captured by the suite executor")
    any(item -> item isa AbstractDict && !Bool(get(item, "captured", false)),
        source_provenance) && push!(warnings,
        "one or more source targets have no Git working-tree provenance")
    identity = Dict{String, Any}(
        "plan" => suite_plan_dict(result.plan),
        "runtime" => string(VERSION),
        "definitions" => definitions,
        "source_provenance" => source_provenance,
        "environment_provenance" => environment_provenance,
        "hardware" => hardware,
        "threads" => Threads.nthreads())
    manifest = Dict{String, Any}(
        "schema_version" => RUN_BUNDLE_SCHEMA,
        "run_id" => logical_id,
        "attempt_id" => physical_id,
        "reuse_key" => _content_digest(identity),
        "evidence" => String(evidence),
        "state" => suite_passed(result) ? "complete" : "failed",
        "verdict" => string(suite_verdict(result)),
        "suite" => string(result.plan.suite.id),
        "profile" => string(result.plan.profile),
        "plan" => suite_plan_dict(result.plan),
        "started_at" => result.started_at,
        "finished_at" => result.finished_at,
        "runtime" => Dict(
            "language" => "julia",
            "version" => string(VERSION),
            "executable" => joinpath(Sys.BINDIR, Base.julia_exename()),
            "threads" => Threads.nthreads()),
        "environment" => Dict(
            "os" => string(Sys.KERNEL),
            "architecture" => string(Sys.ARCH),
            "word_size" => Sys.WORD_SIZE,
            "hardware" => hardware,
            "hardware_ids" => String[String(item["id"]) for item in hardware]),
        "source_provenance" => source_provenance,
        "environment_provenance" => environment_provenance,
        "run_qualifications" => qualifications,
        "collector_capabilities" => sort!(unique!(vcat(
            [string(run.planned.feature.backend) for run in result.runs],
            any(
                run -> run.result isa CheckerResult &&
                    any(!isnothing, run.result.resource_envelopes),
                result.runs) ?
            ["process_resources"] : String[]))),
        "warnings" => warnings)
    return RunBundle(manifest, definitions, observations, diagnostics,
        Dict{String, Any}[])
end

"""
    bundle_passed(bundle::RunBundle) -> Bool

Return whether the manifest is complete and no diagnostic has error severity.
This is an execution check, not a comparison against a performance budget.
Use `compare_bundles` and `comparison_verdict` for a regression decision.
"""
function bundle_passed(bundle::RunBundle)
    get(bundle.manifest, "state", "failed") == "complete" &&
        !any(get(diagnostic, "severity", "") == "error"
        for diagnostic in bundle.diagnostics)
end

"""
    bundle_dict(bundle::RunBundle; include_records=true)

Return a dictionary containing schema, manifest and execution pass flag.
By default also include definitions, observations, diagnostics and artifact
descriptors; set `include_records=false` for metadata alone. Nested collections
are retained, not deep-copied. No integrity verification, measurement or file
export is performed.
"""
function bundle_dict(bundle::RunBundle; include_records::Bool = true)
    payload = Dict{String, Any}(
        "schema_version" => RUN_BUNDLE_SCHEMA,
        "manifest" => bundle.manifest,
        "passed" => bundle_passed(bundle))
    if include_records
        payload["measurement_definitions"] = bundle.measurement_definitions
        payload["observations"] = bundle.observations
        payload["diagnostics"] = bundle.diagnostics
        payload["artifacts"] = bundle.artifacts
    end
    return payload
end

"""
    write_run_bundle(bundle::RunBundle, directory)

Write canonical protocol JSON/JSONL plus SHA-256 `integrity.json` and an empty
`artifacts/` directory, then rename a temporary sibling to the absolute
destination. Return that destination. Parent directories are created; any
existing destination path raises `ArgumentError`. Temporary output is removed
on success or failure. Artifact descriptors are serialized, but referenced
artifact payloads are not copied by this writer.
Serialization/filesystem errors propagate. Saving records does not validate
their correctness, authenticate their origin or establish fresh measurement.

```jldoctest
julia> bundle = RunBundle(Dict{String,Any}("schema_version" => "perfchecker-run-bundle/1", "state" => "complete"), [Dict{String,Any}()], Dict{String,Any}[], Dict{String,Any}[], Dict{String,Any}[]);

julia> mktempdir() do directory
           path = write_run_bundle(bundle, joinpath(directory, "run"));
           verify_run_bundle(path; require_integrity=true)["verified"]
       end
true
```
"""
function write_run_bundle(bundle::RunBundle, directory::AbstractString)
    destination = abspath(String(directory))
    ispath(destination) &&
        throw(ArgumentError("bundle destination already exists: $destination"))
    parent = dirname(destination)
    mkpath(parent)
    temporary = destination * ".tmp-" * string(uuid4())
    mkpath(temporary)
    try
        _write_json(joinpath(temporary, "manifest.json"), bundle.manifest;
            canonical = true)
        _write_json(joinpath(temporary, "measurement-definitions.json"),
            bundle.measurement_definitions; canonical = true)
        _write_jsonl(joinpath(temporary, "observations.jsonl"), bundle.observations)
        _write_jsonl(joinpath(temporary, "diagnostics.jsonl"), bundle.diagnostics)
        _write_json(joinpath(temporary, "artifacts.json"), bundle.artifacts;
            canonical = true)
        _write_json(joinpath(temporary, "integrity.json"),
            _bundle_integrity(temporary); canonical = true)
        mkpath(joinpath(temporary, "artifacts"))
        mv(temporary, destination)
    finally
        isdir(temporary) && rm(temporary; recursive = true, force = true)
    end
    return destination
end

"""
    write_suite_bundle(result, root; run_id=uuid4(), attempt_id=uuid4(),
                       evidence="fresh")

Convert a completed suite result into a portable bundle under `root/run-<id>`.
Return the absolute bundle directory. The atomic writer rejects an existing
destination. The evidence label is supplied by the caller; writing a bundle does
not establish that previously cached observations were freshly measured.
"""
function write_suite_bundle(result::SoftwareSuiteResult, root::AbstractString;
        run_id = uuid4(), attempt_id = uuid4(), evidence::AbstractString = "fresh")
    bundle = _suite_run_bundle(result; run_id, attempt_id, evidence)
    directory = joinpath(abspath(String(root)), "run-$(bundle.manifest["run_id"])")
    return write_run_bundle(bundle, directory)
end

"""
    read_run_bundle(directory; verify_integrity=true, require_integrity=false)

Read and validate a `perfchecker-run-bundle/1` directory. Integrity metadata is
verified by default when present and can be made mandatory with
`require_integrity=true`. Return a [`RunBundle`](@ref), preserving record order
and unknown fields. `verify_integrity=false` skips the integrity check entirely,
including `require_integrity`; use that combination only for deliberate legacy
inspection or migration. Missing JSONL documents are read as empty lists when
the integrity check does not require them.
Unsupported schemas and malformed definition/artifact documents raise
`ArgumentError`; file/JSON errors propagate. This does not open artifact
payloads or execute stored workloads.
"""
function read_run_bundle(directory::AbstractString; verify_integrity::Bool = true,
        require_integrity::Bool = false)
    root = abspath(String(directory))
    isdir(root) || throw(ArgumentError("bundle directory does not exist: $root"))
    verify_integrity && verify_run_bundle(root; require_integrity)
    manifest = _json_parsefile(joinpath(root, "manifest.json"))
    return _read_run_bundle_records(root, manifest)
end

function _read_run_bundle_records(root, manifest)
    get(manifest, "schema_version", nothing) == RUN_BUNDLE_SCHEMA ||
        throw(ArgumentError("unsupported run bundle schema"))
    definitions = _json_parsefile(joinpath(root, "measurement-definitions.json"))
    artifacts = _json_parsefile(joinpath(root, "artifacts.json"))
    definitions isa AbstractVector || throw(ArgumentError("invalid definitions document"))
    artifacts isa AbstractVector || throw(ArgumentError("invalid artifacts document"))
    return RunBundle(manifest, Dict{String, Any}.(definitions),
        _read_jsonl(joinpath(root, "observations.jsonl")),
        _read_jsonl(joinpath(root, "diagnostics.jsonl")),
        Dict{String, Any}.(artifacts))
end

"""
    migrate_run_bundle(source, destination)

Read `source` with integrity checking disabled and save its records to a new
destination using [`write_run_bundle`](@ref). Return the absolute destination;
source files are unchanged and existing destinations are rejected. This adds
digest protection to the records now read; it cannot retroactively prove a
legacy bundle's authenticity. Artifact payloads are not copied. Parsing and
writing errors propagate.
"""
function migrate_run_bundle(source::AbstractString, destination::AbstractString)
    bundle = read_run_bundle(source; verify_integrity = false)
    return write_run_bundle(bundle, destination)
end

"""
    list_run_bundles(root; recursive=false)

Read manifests in child bundle directories and return them with `bundle_path`.
A missing root returns an empty vector. Unreadable or foreign manifests are
ignored. This is discovery only: call `read_run_bundle` to verify bundle integrity
before using its observations.
"""
function list_run_bundles(root::AbstractString; recursive::Bool = false)
    directory = abspath(String(root))
    isdir(directory) || return Dict{String, Any}[]
    manifests = Dict{String, Any}[]
    entries = if recursive
        sort!([walk_root
               for (walk_root, _, files) in walkdir(directory)
               if "manifest.json" in files])
    else
        sort!(readdir(directory; join = true))
    end
    for entry in entries
        isdir(entry) || continue
        manifest_path = joinpath(entry, "manifest.json")
        isfile(manifest_path) || continue
        try
            manifest = _json_parsefile(manifest_path)
            get(manifest, "schema_version", nothing) == RUN_BUNDLE_SCHEMA || continue
            manifest["bundle_path"] = entry
            push!(manifests, manifest)
        catch error
            @debug "ignoring unreadable PerfChecker bundle" entry exception=(
                error, catch_backtrace())
        end
    end
    return manifests
end

function _validate_provider_definition(definition)
    definition isa AbstractDict ||
        throw(ArgumentError("provider definition must be an object"))
    for key in ("id", "metric", "unit")
        value = get(definition, key, nothing)
        value isa AbstractString && !isempty(value) ||
            throw(ArgumentError("provider definition requires $key"))
    end
    occursin('.', definition["metric"]) ||
        throw(ArgumentError("provider metrics must use a namespaced identifier"))
    return Dict{String, Any}(string(key) => value for (key, value) in pairs(definition))
end

function _validate_provider_observation(observation, definitions, run_id, attempt_id,
        case_id, target_id)
    observation isa AbstractDict ||
        throw(ArgumentError("provider observation must be an object"))
    metric = get(observation, "metric", nothing)
    metric isa AbstractString && occursin('.', metric) ||
        throw(ArgumentError("provider observation requires a namespaced metric"))
    value = get(observation, "value", nothing)
    value isa Number || throw(ArgumentError("provider observation value must be numeric"))
    value isa AbstractFloat && !isfinite(value) &&
        throw(ArgumentError("provider observation value must be finite"))
    definition = get(observation, "measurement_definition", nothing)
    haskey(definitions, definition) ||
        throw(ArgumentError("provider observation references an unknown definition"))
    unit = get(observation, "unit", nothing)
    unit isa AbstractString && !isempty(unit) ||
        throw(ArgumentError("provider observation requires an explicit unit"))
    metric == definitions[definition]["metric"] ||
        throw(ArgumentError("provider observation metric differs from its definition"))
    unit == definitions[definition]["unit"] ||
        throw(ArgumentError("provider observation unit differs from its definition"))
    attributes = get(observation, "attributes", Dict{String, Any}())
    attributes isa AbstractDict ||
        throw(ArgumentError("observation attributes must be an object"))
    if metric == "network.io.payload"
        get(attributes, "capture_layer", nothing) == "application" ||
            throw(ArgumentError("payload network metrics require capture_layer=application"))
        get(attributes, "direction", nothing) in ("in", "out", "bidirectional") ||
            throw(ArgumentError("payload network metrics require an explicit direction"))
    end
    normalized = Dict{String, Any}(string(key) => item
    for (key, item) in pairs(observation))
    normalized["record_type"] = "observation"
    normalized["run_id"] = run_id
    normalized["attempt_id"] = attempt_id
    normalized["case_id"] = string(get(normalized, "case_id", case_id))
    normalized["target_id"] = string(get(normalized, "target_id", target_id))
    normalized["aggregation"] = get(normalized, "aggregation", "sample")
    normalized["scope"] = get(normalized, "scope", "workload")
    normalized["attributes"] = Dict{String, Any}(
        string(key) => item for (key, item) in pairs(attributes))
    return normalized
end

function _provider_result(payload::AbstractDict)
    get(payload, "schema_version", nothing) == PROVIDER_RESULT_SCHEMA ||
        throw(ArgumentError("unsupported provider result schema"))
    definitions = [_validate_provider_definition(definition)
                   for definition in get(payload, "measurement_definitions", Any[])]
    definition_index = Dict(definition["id"] => definition for definition in definitions)
    length(definition_index) == length(definitions) ||
        throw(ArgumentError("provider definition identifiers must be unique"))
    run_id = try
        string(UUID(string(get(payload, "run_id", uuid4()))))
    catch
        throw(ArgumentError("provider run_id must be a UUID"))
    end
    attempt_id = try
        string(UUID(string(get(payload, "attempt_id", uuid4()))))
    catch
        throw(ArgumentError("provider attempt_id must be a UUID"))
    end
    case_id = string(get(payload, "case_id", "external"))
    target_id = string(get(payload, "target_id", case_id))
    observations = [_validate_provider_observation(observation, definition_index,
                        run_id, attempt_id, case_id, target_id)
                    for observation in get(payload, "observations", Any[])]
    diagnostics = Dict{String, Any}[Dict{String, Any}(string(key) => item
                                    for (key, item) in pairs(diagnostic))
                                    for diagnostic in get(payload, "diagnostics", Any[])]
    for diagnostic in diagnostics
        diagnostic["record_type"] = "diagnostic"
        diagnostic["run_id"] = run_id
        diagnostic["attempt_id"] = attempt_id
        diagnostic["case_id"] = get(diagnostic, "case_id", case_id)
        diagnostic["target_id"] = get(diagnostic, "target_id", target_id)
    end
    artifacts = Dict{String, Any}[Dict{String, Any}(string(key) => item
                                  for (key, item) in pairs(artifact))
                                  for artifact in get(payload, "artifacts", Any[])]
    manifest = Dict{String, Any}(
        "schema_version" => RUN_BUNDLE_SCHEMA,
        "run_id" => run_id,
        "attempt_id" => attempt_id,
        "reuse_key" => string(get(payload, "reuse_key", _content_digest(payload))),
        "evidence" => string(get(payload, "evidence", "fresh")),
        "state" => string(get(payload, "state", "complete")),
        "suite" => string(get(payload, "suite", "external")),
        "case_id" => case_id,
        "started_at" => string(get(payload, "started_at", "")),
        "finished_at" => string(get(payload, "finished_at", "")),
        "runtime" => get(payload, "runtime", Dict("language" => "unknown")),
        "environment" => get(payload, "environment", Dict{String, Any}()),
        "collector_capabilities" => get(payload, "collector_capabilities", String[]),
        "warnings" => get(payload, "warnings", String[]))
    return RunBundle(manifest, definitions, observations, diagnostics, artifacts)
end

"""
    read_provider_result(path)

Parse `perfchecker-provider-result/1` JSON and return a [`RunBundle`](@ref).
Validate measurement definitions, unique definition IDs, numeric observations
and references, normalizing run/attempt UUIDs and record identity. Omitted
UUIDs are generated; optional runtime/environment fields are retained and
execution state defaults to `complete`. This normalization is independent of
executing the provider or checking workload correctness.
Unsupported schema or invalid records raise `ArgumentError`; file and JSON
errors propagate. No files or artifact payloads are written.
"""
function read_provider_result(path::AbstractString)
    _provider_result(_json_parsefile(abspath(String(path))))
end

function _failed_provider_bundle(spec::ExternalCommandSpec, message::String)
    run_id = string(uuid4())
    attempt_id = string(uuid4())
    diagnostic = Dict{String, Any}(
        "record_type" => "diagnostic",
        "run_id" => run_id,
        "attempt_id" => attempt_id,
        "case_id" => string(spec.id),
        "rule_id" => "provider.failed",
        "severity" => "error",
        "message" => message,
        "fingerprint" => _content_digest((spec.id, message)),
        "evidence" => Dict("language" => spec.language))
    manifest = Dict{String, Any}(
        "schema_version" => RUN_BUNDLE_SCHEMA,
        "run_id" => run_id,
        "attempt_id" => attempt_id,
        "reuse_key" => _content_digest(external_command_dict(spec)),
        "evidence" => "fresh",
        "state" => "failed",
        "suite" => "external",
        "case_id" => string(spec.id),
        "runtime" => Dict("language" => spec.language),
        "environment" => Dict(
            "os" => string(Sys.KERNEL), "architecture" => string(Sys.ARCH)),
        "collector_capabilities" => String[],
        "warnings" => String[])
    return RunBundle(manifest, Dict{String, Any}[], Dict{String, Any}[],
        [diagnostic], Dict{String, Any}[])
end

function _remove_temporary_tree(path::AbstractString)
    isdir(path) || return nothing
    last_error = nothing
    for attempt in 1:40
        try
            if Sys.iswindows() && VERSION >= v"1.12"
                for (root, directories, files) in walkdir(path; topdown = false)
                    for file in files
                        rm(joinpath(root, file); force = true,
                            allow_delayed_delete = true)
                    end
                    for directory in directories
                        rm(joinpath(root, directory); force = true,
                            allow_delayed_delete = true)
                    end
                end
                rm(path; force = true, allow_delayed_delete = true)
            else
                rm(path; recursive = true, force = true)
            end
            ispath(path) || return nothing
        catch error
            last_error = (error, catch_backtrace())
        end
        sleep(0.05)
    end
    @warn "could not remove temporary directory" path exception=last_error
    return nothing
end

@testitem "Resource envelopes become run-bundle observations" tags=[:unit, :resources,
    :protocol] begin
    using PerfChecker
    import Pkg

    mktempdir() do dir
        write(joinpath(dir, "Project.toml"), """
name = "ResourceFixture"
uuid = "a9badcc7-6e8e-43b8-8b84-ed3ed10dc651"
version = "0.1.0"
""")
        entrypoint = joinpath(dir, "resource.jl")
        write(entrypoint, "perf_workload(state) = nothing\n")
        feature = FeatureSpec(:resource; entrypoint,
            options = Dict(:samples => 1, :seconds => 0.01))
        package = PackageSuite("ResourceFixture"; worker_environment = dir,
            source = dir, versions = VersionNumber[], features = [feature])
        plan = plan_suite(SoftwareSuite(:resources, [package]); profile = :quick,
            version_provider = _ -> VersionNumber[])
        planned = only(plan.runs)

        before = PerfChecker.ProcessMemorySnapshot(42, 1; rss_bytes = 100,
            peak_rss_bytes = 120, private_bytes = 80, provider = "fixture")
        after = PerfChecker.ProcessMemorySnapshot(42, 2; rss_bytes = 140,
            peak_rss_bytes = 160, private_bytes = 90, provider = "fixture")
        external_before = external_memory_snapshot((;
            schema_version = "perfchecker-external-memory/1", live_bytes = 0,
            reserved_bytes = 128, allocated_bytes_total = 64, freed_bytes_total = 64,
            provider = "fixture"))
        external_after = external_memory_snapshot((;
            schema_version = "perfchecker-external-memory/1", live_bytes = 0,
            reserved_bytes = 128, allocated_bytes_total = 96, freed_bytes_total = 96,
            provider = "fixture"))
        envelope = PerfChecker.ResourceEnvelope(0.25, before, after,
            external_before, external_after; external_requested = true)
        checker = PerfChecker.CheckerResult(
            PerfChecker.Table[PerfChecker.Table(times = [10.0], gctimes = [0.0],
                memory = [0], allocs = [0])], nothing, [:resources],
            Pkg.Types.PackageSpec[Pkg.Types.PackageSpec(
                name = "ResourceFixture", version = v"0.1.0")],
            Dict{String, Any}[Dict{String, Any}()],
            Union{Nothing, ResourceEnvelope}[envelope])
        run = FeatureRun(planned, :pass, 0.25, checker, "",
            Dict{String, Any}())
        result = SoftwareSuiteResult(plan, "start", "finish", [run])
        bundle = PerfChecker._suite_run_bundle(result)

        @test "process_resources" in bundle.manifest["collector_capabilities"]
        definitions = Set(record["id"] for record in bundle.measurement_definitions)
        @test "process.rss.delta/v1" in definitions
        @test "external.live.delta/v1" in definitions
        rss = only(filter(
            record -> record["measurement_definition"] == "process.rss.delta/v1",
            bundle.observations))
        @test rss["value"] == 40
        @test rss["aggregation"] == "collector_envelope"
        @test rss["scope"] == "isolated_worker_process"
    end
end

function _remove_temporary_file(path::AbstractString)
    isfile(path) || return nothing
    last_error = nothing
    for attempt in 1:40
        try
            if Sys.iswindows() && VERSION >= v"1.12"
                rm(path; force = true, allow_delayed_delete = true)
            else
                rm(path; force = true)
            end
            ispath(path) || return nothing
        catch error
            last_error = (error, catch_backtrace())
        end
        sleep(0.05)
    end
    @warn "could not remove provider result file" path exception=last_error
    return nothing
end

"""
    run_external_command(spec::ExternalCommandSpec; bundle_root=nothing, strict=false)

Start the configured command in its directory, adding its environment plus
`PERFCHECKER_OUTPUT` (a temporary JSON path) and `PERFCHECKER_CASE_ID`.
Return a [`RunBundle`](@ref). Timeout, nonzero exit or missing result file produce
a failed bundle; invalid result JSON/schema and launch failures propagate.
Nonempty stderr on a successful result becomes a bounded warning diagnostic.
Owned process trees are stopped and temporary result/output resources cleaned
before returning; arbitrary provider-created files remain provider-owned.

If `bundle_root` is set, write `run-<run_id>` there, including failed evidence.
With `strict=true`, an unsuccessful bundle raises an error after optional
writing. This explicitly executes external code; an exit code alone does not
establish workload correctness or a performance-budget pass.
"""
function run_external_command(spec::ExternalCommandSpec; bundle_root = nothing,
        strict::Bool = false)
    output_path, output_stream = mktemp()
    close(output_stream)
    rm(output_path; force = true)
    stdout_buffer = IOBuffer()
    stderr_buffer = IOBuffer()
    bundle = nothing
    tree = nothing
    primary_error = nothing
    try
        command = Cmd(Cmd(spec.command); dir = spec.directory)
        command = addenv(command, spec.environment...,
            "PERFCHECKER_OUTPUT" => output_path,
            "PERFCHECKER_CASE_ID" => string(spec.id))
        tree = _spawn_owned_process(command; stdout = stdout_buffer, stderr = stderr_buffer)
        process = tree.process
        wait_status = timedwait(() -> !process_running(process), spec.timeout_seconds;
            pollint = 0.05)
        if wait_status === :timed_out
            _stop_owned_process(tree)
            bundle = _failed_provider_bundle(spec,
                "provider timed out after $(spec.timeout_seconds) seconds")
        else
            _stop_owned_process(tree)
            wait(process)
            exit_code = process.exitcode
            process_succeeded = success(process)
            stderr_text = String(take!(stderr_buffer))
            if !process_succeeded
                detail = isempty(strip(stderr_text)) ? "no stderr" :
                         first(stderr_text, 4096)
                bundle = _failed_provider_bundle(spec,
                    "provider exited with code $exit_code: $detail")
            elseif !isfile(output_path)
                bundle = _failed_provider_bundle(spec,
                    "provider did not write PERFCHECKER_OUTPUT")
            else
                bundle = read_provider_result(output_path)
                bundle.manifest["provider"] = external_command_dict(spec)
                if !isempty(strip(stderr_text))
                    push!(bundle.diagnostics,
                        Dict{String, Any}(
                            "record_type" => "diagnostic",
                            "run_id" => bundle.manifest["run_id"],
                            "attempt_id" => bundle.manifest["attempt_id"],
                            "case_id" => string(spec.id),
                            "rule_id" => "provider.stderr",
                            "severity" => "warning",
                            "message" => first(stderr_text, 4096),
                            "fingerprint" => _content_digest(stderr_text),
                            "evidence" => Dict{String, Any}()))
                end
            end
        end
    catch error
        primary_error = error
        rethrow()
    finally
        _cleanup_owned_process(tree,
            (() -> close(stdout_buffer), () -> close(stderr_buffer),
                () -> begin
                    _remove_temporary_file(output_path)
                    ispath(output_path) &&
                        error("provider result file remained after cleanup")
                end), primary_error)
    end
    if bundle_root !== nothing
        destination = joinpath(abspath(String(bundle_root)),
            "run-$(bundle.manifest["run_id"])")
        write_run_bundle(bundle, destination)
    end
    strict && !bundle_passed(bundle) && error("external provider $(spec.id) failed")
    return bundle
end

@testitem "Portable run bundle protocol" tags=[:unit, :protocol] begin
    using JSON
    using PerfChecker
    import Pkg

    mktempdir() do dir
        @test PerfChecker._json_parsefile(joinpath(pkgdir(PerfChecker), "schemas",
            "perfchecker-run-bundle-v1.schema.json"))["type"] == "object"
        @test PerfChecker._json_parsefile(joinpath(pkgdir(PerfChecker), "schemas",
            "perfchecker-provider-result-v1.schema.json"))["type"] == "object"
        @test PerfChecker._json_parsefile(joinpath(pkgdir(PerfChecker), "schemas",
            "perfchecker-bundle-integrity-v1.schema.json"))["type"] == "object"
        entrypoint = joinpath(dir, "feature.jl")
        write(entrypoint, "perf_workload(state) = nothing\n")
        feature = FeatureSpec(:portable; entrypoint,
            options = Dict(:samples => 1, :seconds => 0.01))
        package = PackageSuite("Example"; environment = dir, source = dir,
            versions = VersionNumber[v"1.0.0"], include_dev = false,
            features = [feature])
        plan = plan_suite(SoftwareSuite(:portable, [package]); profile = :release,
            version_provider = _ -> [v"1.0.0"])
        function fake(_, _, _, _)
            PerfChecker.CheckerResult(
                [PerfChecker.Table(times = [10.0, 12.0], gctimes = [1.0, 0.0],
                    memory = [8, 8], allocs = [1, 1])], nothing, [:portable],
                [Pkg.Types.PackageSpec(name = "Example", version = v"1.0.0")])
        end
        result = run_suite(plan; executor = fake)
        bundle_path = write_suite_bundle(result, joinpath(dir, "bundles"))
        bundle = read_run_bundle(bundle_path)
        @test bundle_passed(bundle)
        @test bundle.manifest["schema_version"] == "perfchecker-run-bundle/1"
        @test length(bundle.observations) == 8
        @test Set(observation["unit"] for observation in bundle.observations) ==
              Set(["ns", "By", "1"])
        @test all(occursin("::", observation["comparison_key"])
        for observation in bundle.observations)
        @test isdir(joinpath(bundle_path, "artifacts"))
        @test verify_run_bundle(bundle_path; require_integrity = true)["verified"]

        legacy_path = joinpath(dir, "legacy-bundle")
        cp(bundle_path, legacy_path)
        rm(joinpath(legacy_path, "integrity.json"))
        @test verify_run_bundle(legacy_path)["status"] == "legacy_unverified"
        @test_throws ArgumentError verify_run_bundle(
            legacy_path; require_integrity = true)
        migrated_path = migrate_run_bundle(legacy_path, joinpath(dir, "migrated-bundle"))
        @test verify_run_bundle(migrated_path; require_integrity = true)["verified"]

        corrupt_path = joinpath(dir, "corrupt-bundle")
        cp(bundle_path, corrupt_path)
        open(joinpath(corrupt_path, "observations.jsonl"), "a") do io
            println(io, "{}")
        end
        @test_throws ArgumentError read_run_bundle(corrupt_path)

        provider_path = joinpath(dir, "provider.json")
        write(provider_path,
            JSON.json(Dict(
                "schema_version" => "perfchecker-provider-result/1",
                "suite" => "mixed",
                "case_id" => "http-client",
                "runtime" => Dict("language" => "python", "version" => "3"),
                "measurement_definitions" => [Dict(
                    "id" => "network.io.payload/application-v1",
                    "metric" => "network.io.payload", "unit" => "By")],
                "observations" => [Dict(
                    "metric" => "network.io.payload", "value" => 128,
                    "unit" => "By", "measurement_definition" => "network.io.payload/application-v1",
                    "attributes" => Dict("capture_layer" => "application",
                        "direction" => "out"))])))
        provider = read_provider_result(provider_path)
        @test bundle_passed(provider)
        @test provider.observations[1]["attributes"]["direction"] == "out"

        invalid_path = joinpath(dir, "invalid-provider.json")
        invalid = PerfChecker._json_parsefile(provider_path)
        delete!(invalid["observations"][1]["attributes"], "direction")
        write(invalid_path, JSON.json(invalid))
        @test_throws ArgumentError read_provider_result(invalid_path)
        invalid_unit = PerfChecker._json_parsefile(provider_path)
        invalid_unit["observations"][1]["unit"] = "kB"
        write(invalid_path, JSON.json(invalid_unit))
        @test_throws ArgumentError read_provider_result(invalid_path)

        script = joinpath(dir, "provider.jl")
        write(script, """
using JSON
write(ENV["PERFCHECKER_OUTPUT"], JSON.json(Dict(
    "schema_version" => "perfchecker-provider-result/1",
    "suite" => "external", "case_id" => ENV["PERFCHECKER_CASE_ID"],
    "runtime" => Dict("language" => "julia-provider"),
    "measurement_definitions" => [Dict("id" => "custom.work/v1",
        "metric" => "custom.work", "unit" => "1")],
    "observations" => [Dict("metric" => "custom.work", "value" => 42,
        "unit" => "1", "measurement_definition" => "custom.work/v1")]
)))
""")
        spec = ExternalCommandSpec(:external, "julia-provider",
            [joinpath(Sys.BINDIR, Base.julia_exename()), "--startup-file=no",
                "--project=$(Base.active_project())", script]; directory = dir)
        external = run_external_command(spec)
        @test bundle_passed(external)
        @test external.observations[1]["value"] == 42
        @test !haskey(external_command_dict(spec), "environment")
        PerfChecker._remove_temporary_tree(dir)
    end
end
