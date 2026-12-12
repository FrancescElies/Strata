#!/usr/bin/env nu
# Place at the root of Niko1221/Strata. Linux Intel SYCL native build.
# Reference: docs/INTEL_ARC.md, docs/INTEL.md, docs/SOURCE_INSTALL.md.
const ROOT = path self .
const BUILD = 'build-sycl'

# Install Intel oneAPI compiler and MKL.
export def --env "strata oneapi-install" [] {
    ^sudo apt install -y wget gpg gpg-agent

    ^wget -O- https://apt.repos.intel.com/intel-gpg-keys/GPG-PUB-KEY-INTEL-SW-PRODUCTS.PUB
    | ^gpg --dearmor
    | ^sudo tee /usr/share/keyrings/oneapi-archive-keyring.gpg
    | ignore

    "deb [signed-by=/usr/share/keyrings/oneapi-archive-keyring.gpg] https://apt.repos.intel.com/oneapi all main"
    | ^sudo tee /etc/apt/sources.list.d/oneAPI.list
    | ignore

    ^sudo apt update

    ^sudo apt install -y intel-oneapi-compiler-dpcpp-cpp intel-oneapi-mkl-devel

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

# Bash is used only to load Intel's environment and run the requested program.
# Positional arguments avoid shell interpolation of paths or user arguments.
def --wrapped intel [...args: string] {
    let setup = ($env.ONEAPI_SETVARS? | default '/opt/intel/oneapi/setvars.sh' | path expand)
    if not ($setup | path exists) {
        error make {msg: $"Missing ($setup). Install oneAPI 2026.1+ or set ONEAPI_SETVARS."}
    }
    with-env {ONEAPI_DEVICE_SELECTOR: 'level_zero:gpu', SYCL_CACHE_PERSISTENT: '0', ZES_ENABLE_SYSMAN: '1', STRATA_VERIFY_DEVICE_PLAN: '1', STRATA_UMA: '1', STRATA_UMA_HEADROOM_GIB: ($env.STRATA_UMA_HEADROOM_GIB? | default '6' | into string)} {
        ^bash -c 'source "$1" >&2 || exit $?; shift; exec "$@"' strata-env $setup ...$args
    }
}

def check-root [] {
    if $nu.os-info.name != 'linux' { error make {msg: 'This toolkit targets Linux Intel graphics.'} }
    if not ($ROOT | path join engine sycl CMakeLists.txt | path exists) {
        error make {msg: 'Place toolkit.nu in the Strata checkout root.'}
    }
}

def binary [] { $ROOT | path join $BUILD strata }

export def "strata deps" [] {
    check-root
    ^sudo apt install build-essential cmake ninja-build git pciutils intel-opencl-icd libze1 libze-intel-gpu1
}

export def "strata doctor" [] {
    check-root
    print 'Kernel and GPU:'
    ^uname -r
    ^lspci -nn | lines | where {|l| $l =~ '(?i)vga|display|3d controller'} | to text | print
    print 'Render nodes and groups:'
    if ('/dev/dri' | path exists) { ls -l /dev/dri | print }
    ^id
    ^free -h
    print 'oneAPI compiler and Level Zero devices:'
    intel icpx --version
    intel sycl-ls
    print 'Build artifact:'
    print {path: (binary), exists: (binary | path exists)}
}

# Default is portable JIT. Pass an AOT target only after checking ocloc support.
export def "strata build" [--jobs(-j): int = 4, --aot: string, --tests] {
    check-root
    if $jobs < 1 { error make {msg: 'jobs must be positive'} }
    intel icpx --version
    let dir = ($ROOT | path join $BUILD)
    let parity = if $tests { 'ON' } else { 'OFF' }
    let target = $aot | default ''
    intel cmake -S ($ROOT | path join engine sycl) -B $dir -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER=icx -DCMAKE_CXX_COMPILER=icpx $"-DSTRATA_SYCL_PARITY=($parity)" $"-DSTRATA_SYCL_AOT=($target)"
    if $tests {
        intel cmake --build $dir --parallel ($jobs | into string)
    } else {
        intel cmake --build $dir --target strata --parallel ($jobs | into string)
    }
    if not (binary | path exists) { error make {msg: 'Build did not produce build-sycl/strata'} }
    intel (binary) --version
}

export def "strata test" [] {
    check-root
    intel ctest --test-dir ($ROOT | path join $BUILD) --output-on-failure --no-tests=error
}

export def "strata status" [] {
    check-root
    print {root: $ROOT, binary: (binary), built: (binary | path exists)}
    ^git -C $ROOT rev-parse --short HEAD
    if (binary | path exists) { intel (binary) --version }
}

export def --wrapped "strata engine" [...args: string] {
    check-root
    if not (binary | path exists) { error make {msg: 'Run strata build first.'} }
    cd $ROOT
    intel (binary) ...$args
}

# Native server: pass an existing, model-specific run config using the server's
# own CLI flags. Inspect `strata server --help` first. No automatic model packing.
export def --wrapped "strata server" [...args: string] {
    check-root
    let py = ($ROOT | path join .venv bin python)
    let server = ($ROOT | path join engine sycl serve server_intel.py)
    if not ($py | path exists) { error make {msg: 'Create the Python environment with strata python first.'} }
    if not ($server | path exists) { error make {msg: 'Intel server wrapper not found in checkout.'} }
    cd $ROOT
    intel $py $server ...$args
}

# Set up Python only; never invoke setup.sh (which currently rejects iGPUs).
export def "strata python" [--requirements: path, --python: string = '3.12'] {
    check-root
    if (which uv | is-empty) { error make {msg: 'Install uv first: https://docs.astral.sh/uv/getting-started/installation/'} }
    let req = if $requirements == null { null } else { $requirements | path expand }
    let venv = ($ROOT | path join .venv)
    let py = ($venv | path join bin python)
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

# List native run configurations by filename. Do not mix with llama.cpp GGUF folders.
export def "strata configs" [] {
    glob ($ROOT | path join 'strata-*.json')
    | where {|p| not ($p | str ends-with '.native.json') }
}

# Create a native run config from explicit engine arguments and a tokenizer folder.
# Use absolute host paths for all model/pack paths in args; no Docker /work paths.
export def --wrapped "strata config" [name: string, tokenizer: path, ...engine_args: string] {
    check-root
    if not ($name =~ '^[a-zA-Z0-9._-]+$') { error make {msg: 'Invalid model name'} }
    let tok = $tokenizer | path expand
    if not ($tok | path exists) { error make {msg: $"Tokenizer not found: ($tok)"} }
    if ($engine_args | is-empty) { error make {msg: 'Supply model-specific engine arguments after --; see strata engine --help.'} }
    let file = $ROOT | path join $"strata-($name).json"
    if ($file | path exists) { error make {msg: $"Config already exists: ($file)"} }
    {exe: (binary), cwd: $ROOT, backend: 'sycl', model_name: $name, tokenizer: $tok, args: $engine_args, parallel: 1}
    | to json | save $file
    print $file
}

# Prepare a separate native copy of a run config. Never overwrite the original.
# Reject Docker paths instead of guessing host mount translations.
def --wrapped serve-native [port: int, config?: any, ...args: string] {
    check-root
    if not (binary | path exists) { error make {msg: 'Run strata build first.'} }
    let selected = if $config == null or $config == '' {
        let choices = strata configs
        if ($choices | is-empty) { error make {msg: 'No run configs. Create one with strata config or supply an existing native JSON config.'} }
        if ($choices | length) == 1 { $choices | first } else { $choices | input list 'Strata model config' }
    } else { $config | path expand }
    if $selected == null { return }
    let cfg = open $selected
    if ($cfg.args? | default [] | is-empty) { error make {msg: 'Config must contain model-specific engine args.'} }
    if ($cfg.tokenizer? | default '' | is-empty) { error make {msg: 'Config must specify a tokenizer directory.'} }
    let cwd = $cfg.cwd? | default $ROOT
    let paths = [$cwd $cfg.tokenizer] | append $cfg.args
    if ($paths | any {|p| ($p | into string | str starts-with '/work/') }) {
        error make {msg: 'Docker /work paths found. Convert model, tokenizer and cwd paths to absolute native host paths first.'}
    }
    # Keep config in its original directory so config-relative paths retain meaning.
    let native = $selected | path dirname | path join $"(($selected | path parse).stem).native.json"
    let native_env = ($cfg.env? | default {} | upsert ONEAPI_DEVICE_SELECTOR 'level_zero:gpu' | upsert STRATA_UMA '1' | upsert STRATA_UMA_HEADROOM_GIB ($env.STRATA_UMA_HEADROOM_GIB? | default '6' | into string) | upsert STRATA_VERIFY_DEVICE_PLAN '1' | upsert SYCL_CACHE_PERSISTENT '0')
    $cfg | upsert exe (binary) | upsert backend 'sycl' | upsert env $native_env | upsert parallel 1 | to json | save -f $native
    print $"Native Strata: (binary)"
    print $"Config: ($native)"
    print $"API: http://127.0.0.1:($port)/v1"
    strata server --engine strata --config $native --host 127.0.0.1 --port ($port | into string) --parallel 1 ...$args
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

export def "strata catalog" [] { model-prep catalog | from json }

export def --wrapped "strata download" [...args: string] { model-prep download ...$args }

# Direct entry point for ai-tools.nu. Parse serve flags in a wrapped command;
# other actions remain raw or explicitly routed.
def --wrapped main [action: string = 'help', ...args: string] {
    match $action {
        'serve' => {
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
        'python' => { strata python }
        'build' => { strata build }
        'config' => {
            if ($args | length) < 2 { error make {msg: 'Usage: config <name> <tokenizer> ...engine_args'} }
            strata config ($args | get 0) ($args | get 1) ...($args | skip 2)
        }
        'doctor' => { strata doctor }
        'status' => { strata status }
        _ => { print 'Import with use toolkit.nu *; bridge actions: serve, server, engine, configs, catalog, download, config, doctor, status, python, build' }
    }
}
