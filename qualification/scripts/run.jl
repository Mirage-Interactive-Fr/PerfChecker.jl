using PerfCheckerQualification, TOML, Pkg

# Keep the driver and its sequential workers within a four-thread computation budget.
Threads.nthreads() <= 4 || error("Qualification allows at most four Julia compute threads")
for variable in ("OPENBLAS_NUM_THREADS", "OMP_NUM_THREADS", "MKL_NUM_THREADS",
    "JULIA_NUM_PRECOMPILE_TASKS", "UV_THREADPOOL_SIZE")
    ENV[variable] = "1"
end
ENV["JULIA_NUM_THREADS"] = "1"
ENV["JULIA_NUM_GC_THREADS"] = "1"

root = normpath(joinpath(@__DIR__, "../.."))
plan = TOML.parsefile(get(
    ENV, "PERFCHECKER_PLAN", joinpath(root, ".qualification/plan.toml")))
lane = only(filter(l -> l["id"] == only(ARGS), plan["lanes"]))
actual_os = Sys.iswindows() ? "windows-latest" :
            Sys.islinux() ? "ubuntu-latest" : "unsupported"
actual_os == lane["os"] || error("Lane does not match this platform")
revision = strip(read(`git -C $root rev-parse HEAD`, String))
revision == plan["revision"] || error("Source changed since planning")
output = joinpath(root, ".qualification/results", lane["id"])
mkpath(output)
receipt = Dict{String, Any}("schema" => "perfchecker-qualification-receipt/1",
    "plan_id" => plan["id"], "lane" => lane["id"], "revision" => revision,
    "os" => actual_os, "runtime" => string(VERSION), "status" => "failed",
    "dirty" => !isempty(strip(read(
        `git -C $root status --porcelain --untracked-files=normal`, String))),
    "compute_thread_budget" => 4,
    "environments" => Dict{String, Any}[], "external_revision" => "")
julia = Base.julia_cmd()
environment = mktempdir()

function capture_environment(directory, label)
    records = Dict{String, Any}("label" => label)
    for file in ("Project.toml", "Manifest.toml", "package.json", "package-lock.json")
        source = joinpath(directory, file)
        isfile(source) || continue
        target = label * "-" * file
        cp(source, joinpath(output, target); force = true)
        records[file] = Dict("file" => target, "sha256" => file_digest(source))
        if file == "Manifest.toml"
            manifest = TOML.parsefile(source)
            records["packages"] = [merge(Dict("name" => name),
                                       Dict(key => string(entry[key])
                                       for key in ("uuid", "version",
                                               "git-tree-sha1", "repo-rev")
                                       if haskey(entry, key)))
                                   for (name, entries) in get(manifest, "deps", Dict())
                                   for entry in entries]
        end
    end
    length(records) > 1 || error("No environment captured")
    push!(receipt["environments"], records)
end

function prepare(project = nothing; packages = String[],
        satellites = String[], shared = false, first_check = false)
    if project !== nothing
        cp(joinpath(root, project, "Project.toml"),
            joinpath(environment, "Project.toml"); force = true)
    end
    Pkg.activate(environment)
    Pkg.develop([Pkg.PackageSpec(path = root);
                 [Pkg.PackageSpec(path = joinpath(root, "packages", name))
                  for name in satellites]])
    shared && Pkg.develop(path = joinpath(root, "examples/shared-scenarios"))
    first_check && Pkg.develop(path = joinpath(root, "examples/first-check"))
    isempty(packages) || Pkg.add(packages)
    Pkg.instantiate()
    capture_environment(environment, "julia")
end

function execute(file; tags = "", extra = String[])
    command = `$julia --startup-file=no --project=$environment $(joinpath(root, file)) $extra`
    run(addenv(command, "PERFCHECKER_TEST_TAGS" => tags,
        "PERFCHECKER_SHARED_REPORTS" => joinpath(output, "shared-results"),
        "JULIA_LOAD_PATH" => "@" * (Sys.iswindows() ? ";" : ":") * "@stdlib"))
end

try
    suite = lane["suite"]
    if suite == "style"
        Pkg.activate(environment)
        Pkg.add(Pkg.PackageSpec(name = "JuliaFormatter", version = "1.0.50"))
        capture_environment(environment, "formatter")
        execute("qualification/scripts/style.jl")
    elseif suite == "contracts"
        run(`$julia --startup-file=no --project=$(joinpath(root, "qualification")) $(joinpath(root, "qualification/test/runtests.jl"))`)
        capture_environment(joinpath(root, "qualification"), "qualification")
    elseif suite in ("core", "legacy_protocol")
        # Explicit test environment preserves the exact solver output as evidence.
        project = TOML.parsefile(joinpath(root, "Project.toml"))
        deps = merge(project["deps"], project["extras"])
        compat = Dict(k => v
        for (k, v) in project["compat"] if k == "julia" || haskey(deps, k))
        if suite == "legacy_protocol"
            compat["HTTP"] = "1"
            compat["JSON"] = "=0.21.4"
        end
        write_toml(
            joinpath(environment, "Project.toml"), Dict("deps" => deps, "compat" => compat))
        prepare()
        execute("test/runtests.jl")
    elseif suite == "native"
        prepare("test/environments/native-items"; first_check = true)
        execute("test/runtests.jl"; tags = "v1")
        execute("qualification/shared/contracts.jl")
        execute("examples/first-check/run.jl")
    elseif suite == "shared"
        prepare(;
            packages = ["BenchmarkTools", "Chairmarks", "TestItemRunner", "HTTP", "Oxygen"],
            satellites = ["PerfCheckerWeb"],
            shared = true)
        execute("test/runtests.jl";
            tags = "shared_scenarios,memory_diagnostics,development_provenance,worker_environment")
        execute("test/shared_integration.jl")
        execute("test/shared_legacy.jl")
        execute("test/shared_studio.jl")
    elseif suite == "web"
        run(`node $(joinpath(root, "qualification/shared/web_assets.mjs"))`)
        prepare(
            "test/environments/oxygen-latest"; packages = ["BenchmarkTools", "Chairmarks"],
            satellites = ["PerfCheckerWeb", "PerfCheckerMakie"], shared = true)
        execute("packages/PerfCheckerWeb/test/runtests.jl")
        execute("test/advisor_setup_web.jl")
        execute("test/shared_studio.jl")
        execute("qualification/shared/contracts.jl")
    elseif suite in ("advisor_http1", "advisor_http2")
        project = TOML.parsefile(joinpath(
            root, "test/environments/advisor-ui/Project.toml"))
        project["compat"]["HTTP"] = suite == "advisor_http1" ? "1" : "2"
        write_toml(joinpath(environment, "Project.toml"), project)
        prepare(; satellites = ["PerfCheckerWeb"])
        execute("test/runtests.jl";
            tags = "advisor_setup,advisor_mcp,advisor_http,advisor,advisor_chat")
        execute("test/advisor_setup_web.jl")
    elseif suite == "pluto"
        prepare(; packages = ["Pluto", "PlutoUI", "TestItemRunner", "JSON"],
            satellites = ["PerfCheckerPluto"])
        execute("test/advisor_setup_notebook.jl")
        execute("qualification/shared/pluto.jl")
        execute("packages/PerfCheckerPluto/test/runtests.jl")
        execute("packages/PerfCheckerPluto/test/generated_controls.jl")
        execute("qualification/shared/contracts.jl")
    elseif suite == "plots"
        prepare("test/environments/wgl"; packages = ["CairoMakie", "UnicodePlots"],
            satellites = ["PerfCheckerMakie"])
        execute("packages/PerfCheckerMakie/test/runtests.jl")
        html = joinpath(output, "normalized-browser.html")
        execute("packages/PerfCheckerMakie/test/normalized_browser.jl"; extra = [html])
        observation_html = joinpath(output, "observation-browser.html")
        execute("packages/PerfCheckerMakie/test/observation_browser.jl";
            extra = [observation_html])
        mktempdir() do tooling
            # Match the existing qualification Playwright pin, without adding
            # browser tooling to a product or documentation environment.
            write(joinpath(tooling, "package.json"), "{\"private\":true}")
            npm = Sys.iswindows() ? `cmd /d /c npm.cmd` : `npm`
            browser_environment = (
                "PLAYWRIGHT_BROWSERS_PATH" => joinpath(tooling, "browsers"),
                "npm_config_cache" => joinpath(tooling, "npm-cache"),
                "PERFCHECKER_PLOT_BROWSER_TOOLING" => tooling)
            run(addenv(
                Cmd(
                    `$npm install --ignore-scripts --no-audit --no-fund --save-dev --save-exact playwright@1.63.0`;
                    dir = tooling),
                browser_environment...))
            install = Sys.iswindows() ||
                      get(ENV, "PERFCHECKER_BROWSER_DEPS_READY", "false") == "true" ?
                      `$npm exec -- playwright install chromium` :
                      `$npm exec -- playwright install --with-deps chromium`
            run(addenv(Cmd(install; dir = tooling), browser_environment...))
            capture_environment(tooling, "plot-browser-tooling")
            screenshot = joinpath(output, "normalized-browser.png")
            result = joinpath(output, "normalized-browser-result.json")
            command = `node $(joinpath(root, "packages/PerfCheckerMakie/test/normalized_browser.mjs")) $html $screenshot`
            write(result, read(addenv(command, browser_environment...), String))
            push!(receipt["environments"],
                Dict("label" => "plot-browser",
                    [key => Dict("file" => basename(file), "sha256" => file_digest(file))
                     for (key, file) in (
                        ("html", html), ("screenshot", screenshot), ("result", result))]...))
            observation_result = joinpath(output, "observation-browser-result.txt")
            observation_command = `node $(joinpath(root, "packages/PerfCheckerMakie/test/observation_browser.mjs")) $observation_html`
            write(observation_result,
                read(addenv(observation_command, browser_environment...), String))
            push!(receipt["environments"],
                Dict("label" => "observation-browser",
                    [key => Dict("file" => basename(file), "sha256" => file_digest(file))
                     for (key, file) in (
                        ("html", observation_html), ("result", observation_result))]...))
        end
    elseif suite == "tachikoma"
        prepare(; packages = ["Test", "CairoMakie", "Tachikoma"],
            satellites = ["PerfCheckerTachikoma", "PerfCheckerMakie"])
        captures = joinpath(environment, "terminal-captures")
        withenv("PERFCHECKER_TACHIKOMA_TEST_PIXELS" => "1",
            "PERFCHECKER_TACHIKOMA_CAPTURES" => captures) do
            execute("packages/PerfCheckerTachikoma/test/runtests.jl")
        end
        receipt["terminal_captures"] = [begin
                                            file = "plot-$width-$height.svg"
                                            source = joinpath(captures, file)
                                            isfile(source) ||
                                                error("Missing terminal capture $file")
                                            cp(source, joinpath(output, file);
                                                force = true)
                                            Dict("file" => file,
                                                "sha256" => file_digest(source),
                                                "source" => "Tachikoma TestBackend cells; not a physical terminal")
                                        end
                                        for (width, height) in ((40, 12), (80, 24))]
    elseif suite == "supposition"
        Sys.WORD_SIZE == 64 || error("Supposition qualification requires 64-bit Julia")
        prepare("test/environments/supposition")
        execute("qualification/shared/supposition.jl")
    elseif suite == "legacy_interfaces"
        Sys.WORD_SIZE == 64 || error("Legacy interface qualification requires 64-bit Julia")
        project = TOML.parsefile(joinpath(root, "Project.toml"))
        deps = merge(project["deps"], project["extras"])
        compat = Dict(k => v
        for (k, v) in project["compat"] if k == "julia" || haskey(deps, k))
        write_toml(
            joinpath(environment, "Project.toml"), Dict("deps" => deps, "compat" => compat))
        prepare(; packages = ["Makie", "Oxygen", "Pluto", "Supposition"],
            satellites = ["PerfCheckerWeb", "PerfCheckerPluto", "PerfCheckerMakie"])
        execute("qualification/shared/legacy_runner.jl")
    elseif suite == "analyzers"
        prepare("test/environments/analyzers")
        # SnoopCompile 3.2.10 limits its optional JET dependency to 0.12.
        mktempdir() do snoop
            cp(joinpath(root, "providers/SnoopCompile/Project.toml"),
                joinpath(snoop, "Project.toml"))
            Pkg.activate(snoop)
            Pkg.instantiate()
            capture_environment(snoop, "snoopcompile")
            execute("test/latest_analyzers.jl"; extra = [snoop])
        end
    elseif suite == "docs"
        cd(joinpath(root, "website")) do
            Pkg.activate(".")
            Pkg.develop(path = "..")
            Pkg.instantiate()
        end
        capture_environment(joinpath(root, "website"), "documentation")
        include(joinpath(root, "website/optional-api/assemble.jl"))
        # Match the canonical documentation workflow: incompatible optional
        # dependencies must resolve in separate projects and private depots.
        mktempdir() do optional
            for (slug, owner) in OptionalAPIAssembly.OWNERS
                project = mkpath(joinpath(optional, "$slug-project"))
                cp(joinpath(root, "website/optional-api", slug, "Project.toml"),
                    joinpath(project, "Project.toml"))
                depot = joinpath(
                    get(ENV, "RUNNER_TEMP", optional), "optional-api", "$slug-depot")
                isolated = ("JULIA_DEPOT_PATH" => depot,
                    "JULIA_LOAD_PATH" => "@" * (Sys.iswindows() ? ";" : ":") * "@stdlib",
                    "PERFCHECKER_SOURCE" => root, "PERFCHECKER_API_OWNER" => owner)
                preparation = raw"""
                    using Pkg
                    root = ENV["PERFCHECKER_SOURCE"]
                    owner = ENV["PERFCHECKER_API_OWNER"]
                    specs = [Pkg.PackageSpec(path = root),
                        Pkg.PackageSpec(path = joinpath(root, "packages", owner))]
                    owner == "PerfCheckerTachikoma" && push!(specs,
                        Pkg.PackageSpec(path = joinpath(root, "packages", "PerfCheckerMakie")))
                    Pkg.develop(specs)
                    Pkg.instantiate()
                    """
                try
                    run(addenv(
                        `$julia --startup-file=no --project=$project -e $preparation`,
                        isolated...))
                finally
                    capture_environment(project, "documentation-api-$slug")
                end
                run(addenv(
                    `$julia --startup-file=no --project=$project $(joinpath(root, "website/optional-api/make.jl")) $slug`,
                    isolated...))
                exports = joinpath(root, "website/optional-api/build", revision, slug)
                provenance = TOML.parsefile(joinpath(exports, "api-provenance.toml"))
                records = Dict{String, Any}("label" => "documentation-api-$slug-export")
                for relative in ["api-provenance.toml";
                                 [entry["path"] for entry in provenance["outputs"]]]
                    source = OptionalAPIAssembly.checked_file(exports, relative)
                    target = "documentation-api-$slug-" * replace(relative, '/' => '-')
                    cp(source, joinpath(output, target))
                    records[relative] = Dict("file" => target,
                        "sha256" => file_digest(source))
                end
                push!(receipt["environments"], records)
            end
        end
        run(`$julia --startup-file=no --project=$(joinpath(root, "website")) $(joinpath(root, "website/optional-api/test_assembly.jl"))`)
        run(`$julia --startup-file=no --project=$(joinpath(root, "website")) $(joinpath(root, "website/make.jl"))`)
        capture_environment(joinpath(root, "website"), "documentation-built")
        site = joinpath(root, "website/build/site")
        isfile(joinpath(site, "index.html")) || error("Documentation has no index.html")
        npm = Sys.iswindows() ? `cmd /d /c npm.cmd` : `npm`
        tooling = joinpath(root, "qualification")
        run(Cmd(`$npm ci --ignore-scripts --no-audit --no-fund`; dir = tooling))
        # Prepared local machines can install OS libraries separately; CI keeps
        # the complete dependency installation as its default.
        browser_install = get(ENV, "PERFCHECKER_BROWSER_DEPS_READY", "false") == "true" ?
                          `$npm exec -- playwright install chromium` :
                          `$npm exec -- playwright install --with-deps chromium`
        run(Cmd(browser_install; dir = tooling))
        capture_environment(tooling, "browser-tooling")
        run(`node $(joinpath(root, "qualification/shared/website-browser.mjs")) $output`)
        receipt["site_sha256"] = tree_digest(site)
        mirror = joinpath(root, ".qualification/documentation-github-site")
        ispath(mirror) && rm(mirror; recursive = true)
        cp(site, mirror)

        # Qualify the SFTP export independently. A root build has portable .html
        # links and its own version metadata, unlike the GitHub mirror.
        static_environment = ("PERFCHECKER_DOCS_BASE" => "/",
            "PERFCHECKER_DOCS_URL" => "https://perfchecker.mirageinteractive.fr/")
        run(addenv(
            `$julia --startup-file=no --project=$(joinpath(root, "website")) $(joinpath(root, "website/make.jl"))`,
            static_environment...))
        capture_environment(joinpath(root, "website"), "documentation-static-built")
        run(addenv(
            `node $(joinpath(root, "qualification/shared/static-website-browser.mjs")) $output`,
            static_environment...))
        receipt["static_site_sha256"] = tree_digest(site)
        receipt["static_site_url"] = "https://perfchecker.mirageinteractive.fr/"
        receipt["static_site_base"] = "/"
        static_result = joinpath(output, "static-website-browser-result.json")
        push!(receipt["environments"],
            Dict("label" => "static-browser",
                "result" => Dict("file" => basename(static_result),
                    "sha256" => file_digest(static_result))))

        # Local run -> collect uses the same layout as downloaded CI artifacts.
        # make.jl clears build/, so retain the first site outside it until both
        # exports have passed, then normalize their collection paths.
        cp(site, joinpath(root, "website/build/static-site"))
        rm(site; recursive = true)
        cp(mirror, site)
        rm(mirror; recursive = true)
    elseif suite == "vscode"
        client = get(
            ENV, "PERFCHECKER_VSCODE_ROOT", joinpath(root, ".qualification/vscode"))
        external = strip(read(`git -C $client rev-parse HEAD`, String))
        external == plan["sources"]["vscode"]["revision"] ||
            error("VS Code checkout does not match candidate collection")
        receipt["external_revision"] = external
        receipt["dirty"] |= !isempty(strip(read(
            `git -C $client status --porcelain`, String)))
        npm = Sys.iswindows() ? `cmd /d /c npm.cmd` : `npm`
        run(Cmd(`$npm ci`; dir = client))
        run(Cmd(`$npm test`; dir = client))
        # A client without the native-item contract cannot qualify this V1.
        isfile(joinpath(client, "test/native-items-host.test.mjs")) ||
            error("VS Code candidate lacks native item qualification")
        capture_environment(client, "vscode")
        prepare("test/environments/native-items")
        execute("qualification/shared/contracts.jl")
        run(Cmd(`$npm ci --ignore-scripts --no-audit --no-fund`;
            dir = joinpath(root, "qualification")))
        capture_environment(joinpath(root, "qualification"), "host-tooling")
        host = `node $(joinpath(root, "qualification/shared/vscode-host.mjs")) $client $environment $output`
        host = Sys.islinux() ? `xvfb-run -a $host` : host
        run(addenv(host, "PERFCHECKER_JULIA_EXECUTABLE" => first(julia.exec)))
        host_result = joinpath(output, "vscode-host-result.json")
        push!(receipt["environments"],
            Dict("label" => "vscode-host",
                "result" => Dict(
                    "file" => basename(host_result), "sha256" => file_digest(host_result))))
        run(Cmd(
            `$npm run package -- --out $(joinpath(output, "perfchecker-vscode.vsix"))`;
            dir = client))
        push!(receipt["environments"],
            Dict("label" => "vscode-package",
                "VSIX" => Dict("file" => "perfchecker-vscode.vsix",
                    "sha256" => file_digest(joinpath(output, "perfchecker-vscode.vsix")))))
        receipt["dirty"] |= !isempty(strip(read(
            `git -C $client status --porcelain`, String)))
    else
        error("Suite has no runner: $suite")
    end
    # Test code may not silently change the qualified controller environment.
    for env in receipt["environments"]
        if env["label"] == "julia" && haskey(env, "Manifest.toml")
            file_digest(joinpath(environment, "Manifest.toml")) ==
            env["Manifest.toml"]["sha256"] || error("Environment changed during tests")
        end
    end
    # A lane may not promote source modifications made during preparation/tests.
    receipt["dirty"] |= !isempty(strip(read(
        `git -C $root status --porcelain --untracked-files=normal`, String)))
    strip(read(`git -C $root rev-parse HEAD`, String)) == revision ||
        error("Source revision changed during qualification")
    receipt["status"] = "passed"
finally
    write_toml(joinpath(output, "receipt.toml"), receipt)
end
