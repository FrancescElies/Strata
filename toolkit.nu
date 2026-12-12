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
    with-env {ONEAPI_DEVICE_SELECTOR: 'level_zero:gpu', SYCL_CACHE_PERSISTENT: '0', ZES_ENABLE_SYSMAN: '1', STRATA_UMA: '1', STRATA_UMA_HEADROOM_GIB: ($env.STRATA_UMA_HEADROOM_GIB? | default '6' | into string)} {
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
export def "strata python" [--requirements: path = ./terminal/requirements.txt, --python: string = '3.12'] {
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

# Direct script entry point, in addition to `use toolkit.nu *`.
def main [] {
    print 'Import with: use toolkit.nu *'
    print 'Commands: strata deps, strata doctor, strata build, strata test, strata status, strata engine, strata python, strata server'
}

