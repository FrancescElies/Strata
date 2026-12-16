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

# intel, plus environment that must be set AFTER oneAPI's setvars.sh has run. setvars.sh
# rebuilds LD_LIBRARY_PATH from its own components, so the loader path of an extracted ocloc
# cannot be passed in beforehand: it is exported here, after the source.
def --wrapped intel-after [extra: record, ...args: string] {
    let setup = $env.ONEAPI_SETVARS? | default '/opt/intel/oneapi/setvars.sh' | path expand
    if not ($setup | path exists) {
        error make {
            msg: $"Missing ($setup). Install oneAPI 2026.1+ or set ONEAPI_SETVARS."
        }
    }
    let assigns = ($extra | transpose k v | each {|r| $"($r.k)=($r.v)" })
    with-env (runtime-env) {
        ^bash -c 's="$1"; shift; keep=("$@"); set --; source "$s" >&2 || exit $?; exec env "${keep[@]}"' strata-env $setup ...$assigns ...$args
    }
}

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
    # Decode-side kernels worth turning on. STRATA_HC_Q8 reads the Q8_0 hyper-connections
    # instead of BF16 copies: +8% .. +12% decode on an integrated Arc B390 (Qwen4 Compact,
    # 3 runs per arm, all experts resident). The speed profiles ask for it; balanced keeps
    # the engine's own default.
    let fast = $profile in [performance speculative experimental]
    {
        ONEAPI_DEVICE_SELECTOR: 'level_zero:gpu'
        STRATA_UMA: '1'
        STRATA_UMA_HEADROOM_GIB: $headroom
        STRATA_VERIFY_DEVICE_PLAN: '1'
        SYCL_CACHE_PERSISTENT: (if $profile == 'warm-cache' { '1' } else { '0' })
        ZES_ENABLE_SYSMAN: '1'
        STRATA_HC_Q8: (if $fast { '1' } else { '0' })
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
        [name, headroom_gib, persistent_cache, hc_q8, purpose];
        [balanced, 6, false, false, 'Default UMA profile']
        [conservative, 8, false, false, 'More memory reserved for the OS']
        [warm-cache, 6, true, false, 'Test persistent JIT cache for faster startup']
        [performance, 4, false, true, 'More memory for expert residency, Q8 hyper-connection read on']
        [speculative, 4, false, true, 'MTP draft depth 4; requires compatible sidecar']
        [experimental, 4, false, true, 'MTP draft depth 2; compare against speculative']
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
        ^bash -c 's="$1"; shift; keep=("$@"); set --; source "$s" >&2 || exit $?; exec "${keep[@]}"' strata-env $setup ...$args
    }
}

def check-root [] {
    if $nu.os-info.name != 'linux' { error make {msg: 'This toolkit targets Linux Intel graphics.'} }
    if not ($ROOT | path join engine sycl CMakeLists.txt | path exists) {
        error make {msg: 'Place toolkit.nu in the Strata checkout root.'}
    }
}

# The directory a geometry belongs in, so a build never clobbers another geometry's.
def geometry-build-name [geometry: string] {
    match $geometry {
        'flash_next' => 'sycl'
        'q4_lite' => 'sycl-q4'
        _ => { 'sycl-' + ($geometry | str replace --all '_' '-') }
    }
}

# A build name maps to one directory beside the checkout: build-<name>.
def build-dir [name: string] {
    if not ($name =~ '^[a-zA-Z0-9._-]+$') { error make {msg: 'Invalid build name'} }
    if ($name | str starts-with 'build-') { $name } else { 'build-' + $name }
}

# The engine binary serve/engine/test use. STRATA_BIN wins (an absolute path, for a build of
# another geometry), then STRATA_BUILD (build-<name> beside the checkout: 'sycl' is the
# flash_next build from `strata build`, 'q4' the q4_lite geometry that reads .strata Q4S packs).
def binary [] {
    if ($env.STRATA_BIN? | default '') != '' { return ($env.STRATA_BIN | path expand) }
    let build = $env.STRATA_BUILD? | default $BUILD
    $ROOT | path join (build-dir $build) strata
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

# Default is portable JIT (SPIR-V, compiled by IGC at the first start). An AOT target needs
# `ocloc` on PATH: --ocloc-dir / --ocloc-libdir take an unpacked deb, so no root is needed
# (`apt-get download intel-ocloc && dpkg -x intel-ocloc_*.deb ~/ocloc`). AOT builds take much
# longer (every kernel is compiled for one device at build time) and only run on that device.
#
# --geometry q4_lite is what reads a Qwen4 .strata (Q4S) pack; flash_next is the Qwen3.8 build.
# --name picks build-<name>, so several geometries sit side by side; serve one with
# STRATA_BUILD=<name>. Measured arms are in `strata tune`'s header note.
#
# What moved on an integrated Arc B390 (Qwen4 Compact, interleaved runs): AOT ptl-h is +0..3%
# prompt and even on decode, and it needs -DCMAKE_CXX_FLAGS=-DSTRATA_XMX_SG16=1 today (the
# CMake pattern only treats bmg/lnl as Xe2 builds), and it builds 14 min against 8.
# STRATA_SYCL_I8_ESIMD=OFF costs 10-30% prompt; STRATA_SYCL_NO_ONEMKL=ON costs 15-20% prompt;
# STRATA_SYCL_JIT_STATELESS=OFF is neutral. So on Linux the plain JIT build is the fast one,
# and the switches that pay are runtime ones: see `strata tune`.
export def "strata build" [
    --jobs(-j): int = 4
    --aot: string
    --tests
    --i8-esimd: string = 'AUTO'
    --slow-iq
    --geometry(-g): string = 'flash_next'
    --name(-n): string
    --no-stateless
    --no-onemkl
    --spin-max: int
    --ocloc-dir: path
    --ocloc-libdir: path
] {
    check-root
    if $jobs < 1 { error make {msg: 'jobs must be positive'} }
    if $geometry == '' { error make {msg: 'geometry must not be empty'} }
    let target = $aot | default ''
    if $i8_esimd not-in [AUTO ON OFF] { error make {msg: '--i8-esimd must be AUTO, ON or OFF'} }
    if $ocloc_dir != null {
        let oc = $ocloc_dir | path expand
        if not ($oc | path exists) { error make {msg: $"Not found: ($oc)"} }
        $env.PATH = ($oc | prepend $env.PATH)
    }
    let ocloc_lib = if $ocloc_libdir == null { null } else {
        let lib = $ocloc_libdir | path expand
        if not ($lib | path exists) { error make {msg: $"Not found: ($lib)"} }
        $lib
    }
    if $target != '' and (which ocloc | is-empty) {
        error make {
            msg: 'An AOT build needs ocloc on PATH. Install intel-ocloc, or pass --ocloc-dir (an unpacked deb) with --ocloc-libdir.'
        }
    }
    intel icpx --version
    let build_name = if $name == null or $name == '' { geometry-build-name $geometry } else { $name }
    let dir = $ROOT | path join (build-dir $build_name)
    let parity = if $tests { 'ON' } else { 'OFF' }
    let source = $ROOT | path join engine sycl
    let cmake_source = open --raw ($source | path join CMakeLists.txt)
    mut opts = [
        -DCMAKE_BUILD_TYPE=Release
        -DCMAKE_C_COMPILER=icx
        -DCMAKE_CXX_COMPILER=icpx
        $"-DSTRATA_SYCL_PARITY=($parity)"
        $"-DSTRATA_SYCL_AOT=($target)"
    ]
    if ($ROOT | path join engine cmake strata_geometry.cmake | path exists) {
        $opts = ($opts | append $"-DSTRATA_GEOMETRY=($geometry)")
    } else if $geometry != 'flash_next' {
        error make {msg: 'This checkout has no STRATA_GEOMETRY'}
    }
    if ($target =~ '^ptl') and not ($cmake_source | str contains 'ptl') {
        # ocloc knows ptl-h / ptl-u (Panther Lake, Xe3), but this checkout only marks bmg/lnl as
        # Xe2 builds, so a ptl AOT build also emits SG8 joint_matrix kernels that ocloc rejects
        # for Xe3 ("required subgroup size 8 ... unsupported"). Ask for SG16-only device code.
        print -e 'ptl AOT: adding -DCMAKE_CXX_FLAGS=-DSTRATA_XMX_SG16=1 (the checkout does not treat ptl as Xe2)'
        $opts = ($opts | append '-DCMAKE_CXX_FLAGS=-DSTRATA_XMX_SG16=1')
    }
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
    if ($cmake_source | str contains 'STRATA_SYCL_JIT_STATELESS') {
        let stateless = if $no_stateless { 'OFF' } else { 'ON' }
        $opts = ($opts | append $"-DSTRATA_SYCL_JIT_STATELESS=($stateless)")
    } else if $no_stateless {
        error make {msg: 'This checkout does not expose STRATA_SYCL_JIT_STATELESS'}
    }
    if ($cmake_source | str contains 'STRATA_SYCL_NO_ONEMKL') {
        let mkl = if $no_onemkl { 'ON' } else { 'OFF' }
        $opts = ($opts | append $"-DSTRATA_SYCL_NO_ONEMKL=($mkl)")
    } else if $no_onemkl {
        error make {msg: 'This checkout does not expose STRATA_SYCL_NO_ONEMKL'}
    }
    if $spin_max != null {
        if $spin_max < 1 { error make {msg: '--spin-max must be positive'} }
        if not ($cmake_source | str contains 'STRATA_SYCL_SPIN_MAX') {
            error make {msg: 'This checkout does not expose STRATA_SYCL_SPIN_MAX'}
        }
        $opts = ($opts | append $"-DSTRATA_SYCL_SPIN_MAX=($spin_max | into string)")
    }
    # setvars.sh rebuilds LD_LIBRARY_PATH, so an extracted ocloc's libdir is exported after it.
    if $ocloc_lib == null {
        intel cmake -S $source -B $dir -G Ninja ...$opts
    } else {
        intel-after {LD_LIBRARY_PATH: $ocloc_lib} cmake -S $source -B $dir -G Ninja ...$opts
    }
    if $ocloc_lib == null {
        if $tests {
            intel cmake --build $dir --parallel ($jobs | into string)
        } else {
            intel cmake --build $dir --target strata --parallel ($jobs | into string)
        }
    } else {
        if $tests {
            intel-after {LD_LIBRARY_PATH: $ocloc_lib} cmake --build $dir --parallel ($jobs | into string)
        } else {
            intel-after {LD_LIBRARY_PATH: $ocloc_lib} cmake --build $dir --target strata --parallel ($jobs | into string)
        }
    }
    let built = $dir | path join strata
    if not ($built | path exists) { error make {msg: $"Build did not produce ($built)"} }
    print $"Engine: ($built)"
    print $"Serve a config with this build: STRATA_BUILD=($build_name)"
    intel $built --version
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
    print $"UMA headroom: ($native_env.STRATA_UMA_HEADROOM_GIB) GiB, Q8 hyper-connection read: ($native_env.STRATA_HC_Q8)"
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
        STRATA_SYCL_JIT_STATELESS
        STRATA_SYCL_NO_ONEMKL
        STRATA_SYCL_SPIN_MAX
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

# A median of numbers (null for an empty list).
def median [xs: list] {
    let s = ($xs | sort)
    let n = ($s | length)
    if $n == 0 {
        null
    } else if ($n mod 2) == 1 {
        $s | get (($n / 2) | into int)
    } else {
        ((($s | get (($n / 2) | into int)) + ($s | get ((($n / 2) | into int) - 1))) / 2)
    }
}

# The tok/s of one engine line ending in "-> N tok/s", null when the line is missing.
def line-tok-s [lines: list<string>, pattern: string] {
    let hit = ($lines | where {|l| $l =~ $pattern } | last)
    if $hit == null {
        null
    } else {
        let m = ($hit | parse --regex '->\s*(?<n>[0-9.]+) tok/s')
        if ($m | is-empty) { null } else { $m.0.n | into float }
    }
}

# Sweep the runtime switches that moved decode or prompt speed on this engine, and print a
# table of medians. Runs the engine binary directly (no server, no HTTP), so `--tokens-file`
# must hold a pretokenized prompt: comma- or space-separated token ids.
#
# The arms are environment switches, because that is what this command can vary. The largest
# decode lever on a Qwen4 pack is not one: it is the MTP drafter in the run config
# (`--mtp <...>/mtp/rt --mtp-q4 proj --mtp-hnorm stream` with `--spec 4`), worth +58% decode on
# its own. Put it in the config first, then sweep the env arms against that config.
#
# Why these arms, and what they gave here (Arc B390 integrated, Panther Lake, oneAPI 2026.2.1,
# Qwen4-35B-A3B Compact .strata pack, 3072-token prompt, 128 greedy tokens, 3 runs, medians,
# --headroom 4 --expert-cache 10240 so every expert is resident):
#   baseline          510 prefill / 29.8 decode
#   hc-q8             509 / 32.2    +8% decode: read the Q8_0 hyper-connections directly
#   hc-q8+mmq         492 / 32.0    prompt MMQ adds nothing here and costs a little prompt speed
#   gr-fused          533 / 30.6    fused hyper-connection RMSNorm+projection: +4.5% prefill
#   mmvq-kreg         569 / 24.7    -18% decode: register-cached activation tiles lose here
#   mmvq-old          568 / 28.7    -4% decode: the shipped matvec kernels are the fast ones
# The switch that beat every one of them is not in this table because it is not a switch: the
# expert cache. 4585 slots gave 18 tok/s decode, 10240 gave 30.6. On a shared-memory (UMA) GPU
# `STRATA_UMA_HEADROOM_GIB` decides it, which is what --headroom sets for every arm. Watch the
# slots column: a run clamped to 3000-6000 slots measures the CPU pool, not the GPU.
export def "strata tune" [
    --config(-c): path
    --tokens-file(-t): path
    --max-new: int = 128
    --runs: int = 3
    --max-context: int = 8192
    --expert-cache: int = 0
    --headroom: int = 0
    --arms: list<string> = []
    --set: list<string> = []
] {
    check-root
    if not (binary | path exists) { error make {msg: 'Run strata build first (or set STRATA_BUILD).'} }
    if $tokens_file == null {
        error make {msg: 'Pass --tokens-file with a pretokenized prompt (comma- or space-separated ids).'}
    }
    if $runs < 1 or $max_new < 1 { error make {msg: 'runs and max-new must be positive'} }
    let tokfile = $tokens_file | path expand
    if not ($tokfile | path exists) { error make {msg: $"Not found: ($tokfile)"} }
    let selected = if $config == null or $config == '' {
        let choices = strata configs
        if ($choices | is-empty) {
            error make {msg: 'No run configs. Create one with strata config, or pass --config.'}
        }
        if ($choices | length) == 1 { $choices | first } else { $choices | input list 'Strata model config' }
    } else {
        $config | path expand
    }
    if $selected == null { return }
    let cfg = open $selected
    if ($cfg.args? | default [] | is-empty) { error make {msg: 'Config must contain model-specific engine args.'} }
    let base_env = runtime-env ($cfg.env? | default {})
    mut args = ($cfg.args | each {|a| $a | into string })
    $args = (set-engine-option $args '--max-context' ($max_context | into string))
    if $expert_cache > 0 {
        $args = (set-engine-option $args '--expert-cache' ($expert_cache | into string))
    }
    $args = ($args | append ['--tokens-file' $tokfile '--max-new' ($max_new | into string)])
    let engine_args = $args
    let headroom_env = if $headroom > 0 { {STRATA_UMA_HEADROOM_GIB: ($headroom | into string)} } else { {} }
    let catalogue = {
        baseline: {}
        hc-q8: {STRATA_HC_Q8: '1'}
        mmq: {STRATA_PREFILL_MMQ: '1'}
        'hc-q8+mmq': {STRATA_HC_Q8: '1', STRATA_PREFILL_MMQ: '1'}
        gr-fused: {STRATA_GR_FUSED: '1'}
        'hc-q8+gr-fused': {STRATA_HC_Q8: '1', STRATA_GR_FUSED: '1'}
        mmvq-kreg: {STRATA_MMVQ_KREG: '1'}
        mmvq-old: {STRATA_MMVQ_A2: '0', STRATA_MMVQ_WIDE_32: '0'}
    }
    mut chosen = {}
    if ($arms | is-empty) {
        $chosen = $catalogue
    } else {
        for a in $arms {
            if not ($a in ($catalogue | columns)) {
                error make {msg: $"Unknown arm ($a). Choose from: ($catalogue | columns | str join ', ')"}
            }
            $chosen = ($chosen | upsert $a ($catalogue | get $a))
        }
    }
    for extra in $set {
        let parts = ($extra | split row '=')
        if ($parts | length) < 2 { error make {msg: $"--set wants NAME=VAL or arm:NAME=VAL, got ($extra)"} }
        if ($parts | length) == 2 {
            $chosen = ($chosen | upsert 'custom' (($chosen | get -o custom | default {}) | upsert $parts.0 $parts.1))
        } else {
            let kv = ($extra | split row ':' | get 1)
            let kvp = ($kv | split row '=')
            $chosen = ($chosen | upsert $parts.0 ((($chosen | get -o $parts.0 | default {}) | upsert $kvp.0 $kvp.1)))
        }
    }
    print $"Engine : ($chosen | columns | length) arms, ($runs) runs each, binary (binary), config ($selected)"
    print $"Prompt : ($tokfile), max-new ($max_new), max-context ($max_context)"
    let rows = ($chosen | transpose name switches | each {|arm|
        let arm_env = ($base_env | merge $headroom_env | merge $arm.switches)
        mut pref = []
        mut dec = []
        mut slots = []
        for run in (1..$runs) {
            let res = (with-env $arm_env { do { intel (binary) ...$engine_args } } | complete)
            # the timing summaries are on stdout; stderr carries a same-named progress line
            let out = ($res.stdout | lines)
            let perr = ($res.stderr | lines)
            let p = (line-tok-s $out 'prefill\s+[0-9]+ tokens in')
            let d = (line-tok-s $out '^\s*decode\s+[0-9]+ tokens in')
            let slot_line = ($perr | where {|l| $l =~ 'expert cache [0-9]+ slots' } | last)
            if $p != null { $pref = ($pref | append $p) }
            if $d != null { $dec = ($dec | append $d) }
            if $slot_line != null {
                $slots = ($slots | append (($slot_line | parse --regex 'expert cache (?<n>[0-9]+) slots').0.n))
            }
            if $res.exit_code != 0 {
                print -e $"$($arm.name) run ($run) failed (exit ($res.exit_code))"
            }
        }
        {
            arm: $arm.name
            prefill_tok_s: (median $pref)
            decode_tok_s: (median $dec)
            slots: ($slots | uniq | str join '/')
            runs_ok: ($pref | length)
        }
    })
    $rows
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
        'tune' => {
            if ($args | is-empty) {
                error make {
                    msg: 'For sweep options: cd to Strata, use toolkit.nu *, then strata tune --help'
                }
            }
            strata tune ...$args
        }
        _ => { print 'Import with use toolkit.nu *; bridge actions: status, configs, catalog. Routed actions: serve, server, engine, configs, catalog, download, config, doctor, status, python, build, audit, profiles, bench, tune (import toolkit for typed options)' }
    }
}
