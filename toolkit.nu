#!/usr/bin/env nu
# Place at the root of Niko1221/Strata. Linux Intel SYCL native build.
# Reference: docs/INTEL_ARC.md, docs/INTEL.md, docs/SOURCE_INSTALL.md.
const ROOT = path self .
const BUILD = 'build-sycl'

# Host packages, drivers and SDKs are provisioned once, by the llama.cpp
# toolkit (toolkit deps sycl / toolkit install-npu-driver). This file only
# selects and verifies an existing toolchain.
def llama-src [] {
    $env.LLAMA_SRC? | default ($env.HOME | path join src llama.cpp) | path expand
}

def llama-toolkit-path [] {
    let file = llama-src | path join toolkit.nu
    if ($file | path exists) { $file } else { null }
}

# One model root, shared with the llama.cpp toolkit; derived artifacts live beside it.
def models-root [] {
    $env.LLM_MODELS_ROOT? | default ($env.HOME | path join models) | path expand
}

def data-dir [] {
    $env.STRATA_DATA_DIR? | default (models-root | path join strata-data) | path expand
}

def config-dir [] { data-dir | path join configs }

# Install Intel oneAPI compiler and MKL through the llama.cpp toolkit.
export def --env "strata oneapi-install" [] {
    let toolkit = llama-toolkit-path
    if $toolkit == null {
        error make {
            msg: 'oneAPI provisioning belongs to the llama.cpp toolkit. Set LLAMA_SRC to a llama.cpp checkout with toolkit.nu, then run: toolkit deps sycl'
        }
    }
    print $"Installing oneAPI through ($toolkit)"
    ^nu --no-config-file $toolkit deps sycl
    strata oneapi-use
}

# Select and verify an existing oneAPI installation.
export def --env "strata oneapi-use" [script?: path] {
    let candidates = [
        $script
        $env.ONEAPI_SETVARS?
        "/opt/intel/oneapi/setvars.sh"
        ($env.HOME | path join intel oneapi setvars.sh)
    ]
    | compact
    | each {|p| $p | path expand }
    | where {|p| $p | path exists }

    if ($candidates | is-empty) {
        error make {msg: "oneAPI not found. Run strata oneapi-install"}
    }

    let selected = $candidates | first

    let result = (
        ^bash -c 'source "$1" --force >&2 && icpx --version' _ $selected
        | complete
    )

    if $result.exit_code != 0 {
        error make {msg: $result.stderr}
    }

    let version = (
        $result.stdout
        | parse --regex '(?<major>20\d{2})\.(?<minor>\d+)\.(?<patch>\d+)'
        | first
    )

    let major = $version.major | into int
    let minor = $version.minor | into int

    if ($major < 2026) or ($major == 2026 and $minor < 1) {
        error make {msg: "Strata requires oneAPI 2026.1 or newer"}
    }

    $env.ONEAPI_SETVARS = $selected

    print $"ONEAPI_SETVARS = ($selected)"
    print $result.stdout
}

# Runtime profiles only set documented Strata / SYCL environment variables.
# Explicit environment overrides win over profile defaults.
def runtime-defaults [] {
    let profile = $env.STRATA_PROFILE? | default 'balanced'
    let headroom = match $profile {
        'balanced' => '6'
        'conservative' => '8'
        'warm-cache' => '6'
        'performance' => '4'
        'speculative' => '4'
        'experimental' => '4'
        _ => { error make {msg: $"Unknown STRATA_PROFILE: ($profile)"} }
    }
    {
        ONEAPI_DEVICE_SELECTOR: 'level_zero:gpu'
        STRATA_UMA: '1'
        STRATA_UMA_HEADROOM_GIB: $headroom
        STRATA_VERIFY_DEVICE_PLAN: '1'
        SYCL_CACHE_PERSISTENT: (if $profile == 'warm-cache' { '1' } else { '0' })
        ZES_ENABLE_SYSMAN: '1'
    }
}

def runtime-env [configured: record = {}] {
    let defaults = runtime-defaults
    # A selected profile controls its own memory/cache settings, even if a
    # generated model config contains the old default values.
    let merged = (
        $defaults
        | merge $configured
        | upsert STRATA_UMA_HEADROOM_GIB $defaults.STRATA_UMA_HEADROOM_GIB
        | upsert SYCL_CACHE_PERSISTENT $defaults.SYCL_CACHE_PERSISTENT
    )
    let overrides = (
        $defaults | columns | reduce -f {} {|key, acc|
            let value = $env | get -o $key
            if $value == null { $acc } else {
                $acc | upsert $key ($value | into string)
            }
        }
    )
    $merged | merge $overrides
}

export def "strata profiles" [] {
    [
        [name, headroom_gib, persistent_cache, purpose];
        [balanced, 6, false, 'Default UMA profile']
        [conservative, 8, false, 'More memory reserved for the OS']
        [warm-cache, 6, true, 'Test persistent JIT cache for faster startup']
        [performance, 4, false, 'More memory available for expert residency']
        [speculative, 4, false, 'MTP draft depth 4; requires compatible sidecar']
        [experimental, 4, false, 'MTP draft depth 2; compare against speculative']
    ]
}

export def --env "strata use-profile" [name: string] {
    if $name not-in [
        balanced
        conservative
        warm-cache
        performance
        speculative
        experimental
    ] {
        error make {
            msg: 'Choose balanced, conservative, warm-cache, performance, speculative or experimental'
        }
    }
    $env.STRATA_PROFILE = $name
    runtime-env
}

# Bash is used only to load Intel's environment and run the requested program.
# Positional arguments avoid shell interpolation of paths or user arguments.
def --wrapped intel [...args: string] {
    let setup = $env.ONEAPI_SETVARS? | default '/opt/intel/oneapi/setvars.sh' | path expand
    if not ($setup | path exists) {
        error make {
            msg: $"Missing ($setup). Install oneAPI 2026.1+ or set ONEAPI_SETVARS."
        }
    }
    with-env (runtime-env) {
        ^bash -c 'source "$1" >&2 || exit $?; shift; exec "$@"' strata-env $setup ...$args
    }
}

def check-root [] {
    if $nu.os-info.name != 'linux' { error make {msg: 'This toolkit targets Linux Intel graphics.'} }
    if not ($ROOT | path join engine sycl CMakeLists.txt | path exists) {
        error make {msg: 'Place toolkit.nu in the Strata checkout root.'}
    }
}

# The engine binary serve/engine/test use. STRATA_BIN wins (an absolute path, for a build of
# another geometry), then STRATA_BUILD (build-<name> beside the checkout: 'sycl' is the
# flash_next build from `strata build`, 'q4' the q4_lite geometry that reads .strata Q4S packs).
def binary [] {
    if ($env.STRATA_BIN? | default '') != '' { return ($env.STRATA_BIN | path expand) }
    let build = $env.STRATA_BUILD? | default $BUILD
    if not ($build =~ '^[a-zA-Z0-9._-]+$') { error make {msg: 'Invalid STRATA_BUILD'} }
    let dir = if ($build | str starts-with 'build-') { $build } else { 'build-' + $build }
    $ROOT | path join $dir strata
}

# Build tools only. Level Zero / OpenCL / oneAPI packages are owned by the
# llama.cpp toolkit, which provisions vendor and driver packages on this host.
export def "strata deps" [--dry-run] {
    check-root
    let argv = [apt install -y build-essential cmake ninja-build git pciutils]
    if $dry_run {
        print $"sudo ($argv | str join ' ')"
        print 'GPU runtime packages: toolkit deps sycl (llama.cpp toolkit)'
        return
    }
    ^sudo ...$argv
    let toolkit = llama-toolkit-path
    if $toolkit != null {
        print $"Runtime/GPU packages through ($toolkit)"
        ^nu --no-config-file $toolkit deps sycl
    } else {
        print 'GPU runtime packages are owned by the llama.cpp toolkit: toolkit deps sycl'
        print 'Manual equivalent: sudo apt install intel-opencl-icd libze1 libze-intel-gpu1 libze-dev'
    }
}

export def "strata doctor" [] {
    check-root
    print 'Kernel and GPU:'
    ^uname -r
    ^lspci -nn | lines | where {|l| $l =~ '(?i)vga|display|3d controller'} | to text | print
    print 'Render nodes and groups:'
    if ('/dev/dri' | path exists) {
        ls -l /dev/dri | print
    }
    ^id
    ^free -h
    print 'oneAPI compiler and Level Zero devices:'
    intel icpx --version
    intel sycl-ls
    print 'Build artifact:'
    print {path: (binary), exists: (binary | path exists)}
}

# Default is portable JIT. Pass an AOT target only after checking ocloc support.
export def "strata build" [
    --jobs(-j): int = 4
    --aot: string
    --tests
    --i8-esimd: string = 'AUTO'
    --slow-iq
] {
    check-root
    if $jobs < 1 { error make {msg: 'jobs must be positive'} }
    intel icpx --version
    let dir = $ROOT | path join $BUILD
    let parity = if $tests { 'ON' } else { 'OFF' }
    let target = $aot | default ''
    if $i8_esimd not-in [AUTO ON OFF] { error make {msg: '--i8-esimd must be AUTO, ON or OFF'} }
    let source = $ROOT | path join engine sycl
    let cmake_source = open --raw ($source | path join CMakeLists.txt)
    mut opts = [
        -DCMAKE_BUILD_TYPE=Release
        -DCMAKE_C_COMPILER=icx
        -DCMAKE_CXX_COMPILER=icpx
        $"-DSTRATA_SYCL_PARITY=($parity)"
        $"-DSTRATA_SYCL_AOT=($target)"
    ]
    if ($cmake_source | str contains 'STRATA_SYCL_I8_ESIMD') {
        $opts = ($opts | append $"-DSTRATA_SYCL_I8_ESIMD=($i8_esimd)")
    } else if $i8_esimd != 'AUTO' {
        error make {msg: 'This checkout does not expose STRATA_SYCL_I8_ESIMD'}
    }
    if ($cmake_source | str contains 'STRATA_SYCL_IQ_DECODE_FAST') {
        let fast = if $slow_iq { 'OFF' } else { 'ON' }
        $opts = ($opts | append $"-DSTRATA_SYCL_IQ_DECODE_FAST=($fast)")
    } else if $slow_iq {
        error make {msg: 'This checkout does not expose STRATA_SYCL_IQ_DECODE_FAST'}
    }
    intel cmake -S $source -B $dir -G Ninja ...$opts
    if $tests {
        intel cmake --build $dir --parallel ($jobs | into string)
    } else {
        (intel
            cmake
            --build
            $dir
            --target
            strata
            --parallel
            ($jobs | into string)
        )
    }
    if not (binary | path exists) { error make {msg: 'Build did not produce build-sycl/strata'} }
    intel (binary) --version
}

export def "strata test" [] {
    check-root
    (intel
        ctest
        --test-dir
        ($ROOT | path join $BUILD)
        --output-on-failure
        --no-tests=error
    )
}

# Machine-readable state for the ai-tools bridge and other script callers.
def bridge-status [] {
    check-root
    let bin = binary
    {
        root: $ROOT
        binary: $bin
        built: ($bin | path exists)
        commit: (^git -C $ROOT rev-parse --short HEAD | str trim)
    }
}

export def "strata status" [] {
    let state = bridge-status
    print $state
    if $state.built { intel $state.binary --version }
}

export def --wrapped "strata engine" [...args: string] {
    check-root
    if not (binary | path exists) { error make {msg: 'Run strata build first.'} }
    cd $ROOT
    intel (binary) ...$args
}

# Native server: pass an existing, model-specific run config using the server's
# own CLI flags. Inspect `strata server --help` first. Model preparation is separate.
export def --wrapped "strata server" [...args: string] {
    check-root
    let py = $ROOT | path join .venv bin python
    let server = $ROOT | path join engine sycl serve server_intel.py
    if not ($py | path exists) { error make {msg: 'Create the Python environment with strata python first.'} }
    if not ($server | path exists) { error make {msg: 'Intel server wrapper not found in checkout.'} }
    cd $ROOT
    # Keep the GPU context alive even if Pi is idle or closed.
    if ($env.STRATA_NO_SLEEP? | default '1' | into string) == '0' {
        intel $py $server ...$args
    } else {
        if (which systemd-inhibit | is-empty) {
            error make {
                msg: 'systemd-inhibit missing. Install systemd or explicitly set STRATA_NO_SLEEP=0.'
            }
        }
        (intel
            systemd-inhibit
            --what=sleep:handle-lid-switch
            --mode=block
            --who=Strata
            '--why=GPU inference active'
            $py
            $server
            ...$args
        )
    }
}

# Set up Python only; never invoke setup.sh (which currently rejects iGPUs).
export def "strata python" [--requirements: path, --python: string = '3.12'] {
    check-root
    if (which uv | is-empty) {
        error make {
            msg: 'Install uv first: https://docs.astral.sh/uv/getting-started/installation/'
        }
    }
    let req = if $requirements == null {
        null
    } else {
        $requirements | path expand
    }
    let venv = $ROOT | path join .venv
    let py = $venv | path join bin python
    if $req != null and not ($req | path exists) { error make {msg: $"Requirements not found: ($req)"} }
    if not ($py | path exists) {
        ^uv venv --python $python $venv
    }
    if $req != null {
        ^uv pip install --python $py -r $req
    } else {
        print 'Virtual environment ready. Pass --requirements if your checkout needs additional packages.'
    }
    ^$py --version
}

# List native run configurations: shared data dir first, legacy checkout configs after it
# (same filename in both places keeps the new one). Do not mix with llama.cpp GGUF folders.
export def "strata configs" [] {
    let found = (glob ((config-dir) | path join 'strata-*.json'))
    | append (glob ($ROOT | path join 'strata-*.json'))
    | where {|p| not ($p | str ends-with '.native.json') }
    let rows = ($found | each {|p| {name: ($p | path basename), path: $p} })
    if ($rows | is-empty) { return [] }
    $rows | uniq-by name | get path
}

# Create a native run config from explicit engine arguments and a tokenizer folder.
# Use absolute host paths for all model/pack paths in args; no Docker /work paths.
export def --wrapped "strata config" [name: string, tokenizer: path, ...engine_args: string] {
    check-root
    if not ($name =~ '^[a-zA-Z0-9._-]+$') { error make {msg: 'Invalid model name'} }
    let tok = $tokenizer | path expand
    if not ($tok | path exists) { error make {msg: $"Tokenizer not found: ($tok)"} }
    if ($engine_args | is-empty) {
        error make {
            msg: 'Supply model-specific engine arguments after --; see strata engine --help.'
        }
    }
    let file = config-dir | path join $"strata-($name).json"
    let legacy = $ROOT | path join $"strata-($name).json"
    if ($file | path exists) or ($legacy | path exists) {
        error make {msg: $"Config already exists: ($file)"}
    }
    mkdir (config-dir)
    {
        exe: (binary)
        cwd: $ROOT
        backend: 'sycl'
        model_name: $name
        tokenizer: $tok
        args: $engine_args
        parallel: 1
    }
    | to json
    | save $file
    print $file
}

# Read an existing flag value, supporting both --flag value and --flag=value.
def engine-option [args: list<string>, flag: string] {
    let prefix = $"($flag)="
    let hits = (
        $args
        | enumerate
        | where {|r| $r.item == $flag or ($r.item | str starts-with $prefix) }
    )
    if ($hits | is-empty) { return null }
    if ($hits | length) != 1 { error make {msg: $"Duplicate engine option: ($flag)"} }
    let hit = $hits | first
    if $hit.item == $flag {
        let value = $args | get -o ($hit.index + 1)
        if $value == null or ($value | str starts-with '--') { error make {msg: $"Missing value for ($flag)"} }
        $value
    } else {
        $hit.item | str replace $prefix ""
    }
}

# Replace an option without leaving duplicate flags in the engine command.
def set-engine-option [args: list<string>, flag: string, value: string] {
    let prefix = $"($flag)="
    mut out = []
    mut skip = false
    for arg in $args {
        if $skip {
            $skip = false
        } else if $arg == $flag {
            $skip = true
        } else if not ($arg | str starts-with $prefix) {
            $out = ($out | append $arg)
        }
    }
    $out | append [$flag $value]
}

# Do not invent a drafter path or silently enable speculative decoding on
# unsupported models. Ordinary profiles preserve original model arguments.
def profile-engine-args [cfg: record] {
    let args = $cfg.args | each {|a| $a | into string }
    let profile = $env.STRATA_PROFILE? | default 'balanced'
    if $profile not-in [speculative experimental] { return $args }

    let existing_mtp = (engine-option $args '--mtp')
    let mtp = $env.STRATA_MTP_PATH? | default $existing_mtp
    if $mtp == null or $mtp == '' {
        error make {
            msg: 'Speculative profile requires the model-compatible MTP sidecar. Use an existing --mtp config or set STRATA_MTP_PATH. Otherwise choose performance.'
        }
    }
    let cwd = $cfg.cwd? | default $ROOT
    let full_mtp = (
        if ($mtp | str starts-with '/') or ($mtp | str starts-with '~') {
            $mtp | path expand
        } else {
            $cwd | path join $mtp | path expand
        }
    )
    if not ($full_mtp | path exists) { error make {msg: $"MTP sidecar not found: ($full_mtp)"} }

    let help_result = intel (binary) --help | complete
    let help_text = [$help_result.stdout $help_result.stderr] | str join "\n"
    for flag in ['--mtp' '--spec' '--spec-min-p'] {
        if not ($help_text | str contains $flag) {
            error make {
                msg: $"Cannot verify ($flag) in this engine help. Use performance or inspect strata engine --help."
            }
        }
    }
    let depth = (
        $env.STRATA_SPEC_DEPTH?
        | default (if $profile == 'experimental' { '2' } else { '4' })
        | into int
    )
    let min_p = (
        $env.STRATA_SPEC_MIN_P?
        | default (engine-option $args '--spec-min-p')
        | default '0.5'
        | into float
    )
    if $depth < 1 or $depth > 4 { error make {msg: 'This toolkit restricts speculative depth to 1..4.'} }
    if $min_p < 0 or $min_p > 1 { error make {msg: 'STRATA_SPEC_MIN_P must be between 0 and 1.'} }
    let with_mtp = (set-engine-option $args '--mtp' $full_mtp)
    let with_depth = set-engine-option $with_mtp '--spec' ($depth | into string)
    print -e $"MTP profile: ($profile), depth=($depth), min-p=($min_p). Verify drafting is active in engine logs."
    set-engine-option $with_depth '--spec-min-p' ($min_p | into string)
}

# Prepare a separate native copy of a run config. Never overwrite the original.
# Reject Docker paths instead of guessing host mount translations.
def --wrapped serve-native [port: int, config?, ...args: string] {
    check-root
    if not (binary | path exists) { error make {msg: 'Run strata build first.'} }
    let selected = if $config == null or $config == '' {
        let choices = strata configs
        if ($choices | is-empty) {
            error make {
                msg: 'No run configs. Create one with strata config or supply an existing native JSON config.'
            }
        }
        if ($choices | length) == 1 {
            $choices | first
        } else {
            $choices | input list 'Strata model config'
        }
    } else {
        $config | path expand
    }
    if $selected == null { return }
    let cfg = open $selected
    if ($cfg.args? | default [] | is-empty) { error make {msg: 'Config must contain model-specific engine args.'} }
    if ($cfg.tokenizer? | default '' | is-empty) { error make {msg: 'Config must specify a tokenizer directory.'} }
    let cwd = $cfg.cwd? | default $ROOT
    let engine_args = (profile-engine-args $cfg)
    let paths = [$cwd $cfg.tokenizer] | append $engine_args
    if ($paths | any {|p| ($p | into string | str starts-with '/work/') }) {
        error make {
            msg: 'Docker /work paths found. Convert model, tokenizer and cwd paths to absolute native host paths first.'
        }
    }
    # Keep config in its original directory so config-relative paths retain meaning.
    let native = $selected | path dirname | path join $"(($selected | path parse).stem).native.json"
    let native_env = runtime-env ($cfg.env? | default {})
    # Which engine: STRATA_BIN/STRATA_BUILD always win; else an absolute exe the config already
    # names and that exists (so a config built for another geometry, e.g. build-sycl-q4 for the
    # Qwen4 .strata packs, keeps it); else the build `strata build` made.
    let configured = $cfg.exe? | default '' | into string
    let exe = if ($env.STRATA_BIN? | default '') != '' or ($env.STRATA_BUILD? | default '') != '' {
        binary
    } else if ($configured | str starts-with '/') and ($configured | path exists) {
        $configured | path expand
    } else {
        binary
    }
    $cfg | upsert args $engine_args | upsert exe $exe | upsert backend 'sycl' | upsert env $native_env | upsert parallel 1 | to json | save -f $native
    print $"Native Strata: ($exe)"
    print $"Profile: ($env.STRATA_PROFILE? | default 'balanced')"
    print $"UMA headroom: ($native_env.STRATA_UMA_HEADROOM_GIB) GiB"
    print $"Config: ($native)"
    print $"API: http://127.0.0.1:($port)/v1"
    with-env $native_env {
        strata server --engine strata --config $native --host 127.0.0.1 --port ($port | into string) --parallel 1 ...$args
    }
}

export def --wrapped "strata serve" [config?: path, --port(-p): int = 8080, ...args: string] {
    serve-native $port $config ...$args
}

# Use checkout-local Python APIs, never the hardware-gated installer.
def --wrapped model-prep [...args: string] {
    let py = $ROOT | path join .venv bin python
    let helper = $ROOT | path join strata-models.py
    if not ($py | path exists) { error make {msg: 'Run strata python first.'} }
    if not ($helper | path exists) { error make {msg: $"Missing ($helper)"} }
    ^$py $helper ...$args
}

export def "strata catalog" [] {
    model-prep catalog | from json
}

export def --wrapped "strata download" [...args: string] { model-prep download ...$args }

# The README's Strata packs table, with the build that fits this machine marked.
# `strata download` with no name downloads exactly that build.
export def "strata defaults" [] { model-prep defaults }

# Read the actual build cache and local source, not assumed upstream defaults.
export def "strata audit" [] {
    check-root
    print '=== BUILD CACHE ==='
    let cache = $ROOT | path join $BUILD CMakeCache.txt
    if ($cache | path exists) {
        open --raw $cache
        | lines
        | where {|l| $l =~ '^(STRATA_|CMAKE_BUILD_TYPE:|CMAKE_CXX_COMPILER:|CMAKE_CXX_FLAGS_RELEASE:|MKL_)'}
        | str join "\n"
        | print
    } else { print 'No CMake cache; run strata build.' }
    print '=== LOCAL BUILD OPTION SUPPORT ==='
    let src = open --raw ($ROOT | path join engine sycl CMakeLists.txt)
    for name in [
        STRATA_SYCL_AOT
        STRATA_SYCL_PARITY
        STRATA_SYCL_I8_ESIMD
        STRATA_SYCL_IQ_DECODE_FAST
        STRATA_GEOMETRY
    ] {
        print {option: $name, present: ($src | str contains $name)}
    }
    print '=== DEFAULT RUNTIME (before model config overrides) ==='
    print (runtime-env)
    print '=== PERFORMANCE PROFILE ==='
    print ($env.STRATA_PROFILE? | default 'balanced')
    print '=== DEVICE ==='
    intel sycl-ls
    print '=== SLEEP INHIBITORS ==='
    if (which systemd-inhibit | is-not-empty) { ^systemd-inhibit --list }
}

# Measure end-to-end non-streaming completion on an already running server.
# Prompt token counts come from the API, not an assumed word/token conversion.
export def "strata bench" [
    --port: int = 8080
    --gen: int = 256
    --words: int = 512
    --repeats: int = 3
] {
    if $gen < 1 or $words < 1 or $repeats < 1 { error make {msg: 'gen, words and repeats must be positive'} }
    let base = $"http://127.0.0.1:($port)/v1"
    let key = $env.STRATA_API_KEY? | default 'none'
    let headers = [Authorization $"Bearer ($key)"]
    let models = http get --headers $headers $"($base)/models" | get data
    if ($models | is-empty) { error make {msg: 'No served models'} }
    let model = $models | first | get id
    let prompt = (
        (
            1..$words
            | each {|n| $"Item ($n): explain the tradeoffs of a simple software design." }
            | str join "\n"
        ) + "\nWrite a detailed technical explanation."
    )
    1..$repeats | each {|run|
        let start = (date now)
        let result = (http post --headers $headers --content-type application/json --max-time 30min $"($base)/chat/completions" {
            model: $model
            messages: [{role: 'user', content: $prompt}]
            temperature: 0
            max_tokens: $gen
            stream: false
        })
        let elapsed = (((date now) - $start) | into int) / 1000000000
        let tokens = $result.usage?.completion_tokens? | default null
        {
            run: $run
            model: $model
            prompt_tokens: ($result.usage?.prompt_tokens? | default null)
            completion_tokens: $tokens
            seconds: ($elapsed | math round --precision 2)
            end_to_end_tps: (if $tokens != null and $elapsed > 0 { $tokens / $elapsed | math round --precision 2 } else { null })
        }
    }
}

# Direct entry point for ai-tools.nu. Parse serve flags in a wrapped command;
# other actions remain raw or explicitly routed.
def --wrapped main [action: string = 'help', ...args: string] {
    match $action {
        # Script-mode API for external Nushell modules; mirrors the llama.cpp toolkit.
        'bridge' => {
            match ($args | get 0?) {
                'status' => { bridge-status | to json -r }
                'configs' => { strata configs | to json -r }
                'catalog' => { model-prep catalog }
                _ => { error make {msg: 'Unknown strata bridge action'} }
            }
        }
        'serve' => {
            if ($args | is-empty) { error make {msg: 'Usage: serve <port> [config] [args]'} }
            let port = $args | first | into int
            let config = $args | get -o 1
            let rest = $args | skip 2
            serve-native $port $config ...$rest
        }
        'server' => { strata server ...$args }
        'engine' => { strata engine ...$args }
        'configs' => { strata configs }
        'catalog' => { model-prep catalog }
        'download' => { strata download ...$args }
        'python' => {
            if ($args | is-not-empty) {
                error make {
                    msg: 'For Python options: cd to Strata, use toolkit.nu *, then strata python --help'
                }
            }
            strata python
        }
        'build' => {
            if ($args | is-not-empty) {
                error make {
                    msg: 'For build options: cd to Strata, use toolkit.nu *, then strata build --help'
                }
            }
            strata build
        }
        'config' => {
            if ($args | length) < 2 { error make {msg: 'Usage: config <name> <tokenizer> ...engine_args'} }
            (strata config
                ($args | get 0)
                ($args | get 1)
                ...($args | skip 2)
            )
        }
        'audit' => { strata audit }
        'profiles' => { strata profiles }
        'bench' => {
            if ($args | is-not-empty) {
                error make {
                    msg: 'For benchmark options: cd to Strata, use toolkit.nu *, then strata bench --help'
                }
            }
            strata bench
        }
        'doctor' => { strata doctor }
        'status' => { strata status }
        _ => { print 'Import with use toolkit.nu *; bridge actions: status, configs, catalog. Routed actions: serve, server, engine, configs, catalog, download, config, doctor, status, python, build, audit, profiles, bench (import toolkit for typed options)' }
    }
}
