# Running Strata on an integrated Intel Arc (Panther Lake, Xe3): what we found

Working notes, not a doc for users. They record what this box needed to get Strata serving, and what of that
could become an upstream issue or pull request. Written against the checkout at `0.2.29` (engine component
`strata-q4-lite 0.1.79`), Linux only. Numbers marked **measured here** come from this one machine and one or two
runs; everything else is code reading and is unconfirmed.

## The hardware

| | |
| --- | --- |
| PCI id | `8086:b082` (VGA, rev 04; `lspci` prints "Intel Corporation Device b082") |
| Name | Arc B390, built into the processor (Panther Lake, Xe3 / `bmg` class) |
| Driver | `xe` |
| Memory | no VRAM of its own: one unified pool, 30.89 GiB on this box, 16 cores |
| Reported size | 28.6 GiB (what we put in the tables, so a fit rule has a number) |

Upstream already knows this part exists: `engine/sycl/setup_intel.py` `INTEL_IGPU` maps `b080`/`b081`/`b082`/`b083`
to Arc B390/B370/B365, `docs/INTEL_ARC.md` has an "Integrated Arc GPUs" section, and the engine's UMA planning
(`STRATA_UMA`, `STRATA_UMA_HEADROOM_GIB`) is built for exactly this kind of chip. The measured result in that
section is a Panther Lake Arc B390 at **`8086:b086`**, 62 GiB, Linux 7.2: 26.3 tok/s decode on Swift 1.5 IQ3_XXS,
all 24,576 experts in one 39.97 GiB cache. So the engine can run it; what is missing is every path that *sets it
up*. That is the upstream story, and the reason this page exists.

## The gate, in order

A launch of an Intel iGPU stops in these places, in this order:

1. **`engine/sycl/setup_intel.py`**
   - `is_integrated()`: an id in `INTEL_ARC` is discrete "without asking"; otherwise Level Zero's integrated flag,
     else `DISCRETE_ID_RANGES` (`0x5690-0x56C1`, `0xE200-0xE2FF`). `0xb082` is outside both ranges, so it is
     integrated by every route.
   - `intel_devices()` puts it in `igpus`, never in `intel`.
   - `install()`: `if not intel and igpus: S.fail(IGPU_WHAT, IGPU_NEXT)` — "Strata's Intel engine doesn't support
     built-in Intel graphics yet." That is the refusal users hit. `docs/INTEL_ARC.md` says the same in one line:
     "`./setup.sh --backend sycl` still stops at built-in graphics, so such a GPU runs from a run config written
     by hand."
2. **`terminal/strata_cli/launch/catalog.py`** — `INTEL_ARC` (name, GB by PCI id) and `INTEL_ARC_FAMILIES` (id
   ranges as a fallback). Comment on the table: "An id that is not here is NOT counted: it is skipped, because an
   Intel chip built into the processor shares this vendor id and must never be named as a card." The Terminal
   therefore sees no card, and `strata launch` has nothing to plan against.
3. **`terminal/strata_control/gpu_fit.py`** — `usable_cards()` drops a chip that shares the system memory when the
   PC also has a real card ("it shares the system memory ... so it adds nothing"). With one device it counts.
4. **`terminal/strata_control/intel_spec.py`** — "B-series" is `0xe200-0xe2ff` on `xe`; `0xb082` is not B-series
   there, so `--spec`/drafting decisions never see it.
5. **`terminal/strata_cli/launch/runner.py`** — `intel_chosen()` is true only when the `sycl` engine component is
   installed, and `intel_downloads()` decides whether setup.py runs or `adopt_prepared_files()` is tried;
   `adopt` writes a standalone-host config, which is not what a Qwen4 `.strata` tier on the main engine needs.
6. **`terminal/strata_control/drafting.py`** classes `arc_b` / `intel_igpu` as "not measured".

## What we changed here (local patches, commit `feat: support Arc B390 and Qwen4 main conversion`)

| File | Change | Why |
| --- | --- | --- |
| `engine/sycl/setup_intel.py` | `"b082": ("Arc B390", 28.6)` added to `INTEL_ARC` | moves the id out of the `igpus` list, so `install()` continues instead of `fail()`; also puts it in `PICTURES_ON_BY_DEFAULT_IDS` and the `bmg` branch at line ~325 |
| `terminal/strata_cli/launch/catalog.py` | `"0xb082": ("Arc B390", 28.6)` added to `INTEL_ARC` | makes the Terminal see a card of 28.6 GB |
| `terminal/strata_control/intel_app.py` | `0xb082: "bmg-g31"` added to `INTEL_DEVICE_ARCH` | labels it like Pro B70/B65 so the SYCL engine packages are offered to it (Linux JIT builds for the card anyway; the label matters for the feed's fit rule) |
| `terminal/strata_cli/launch/runner.py` | new `qwen4_main_converts()`; `--backend sycl` now also passed when it is true; `adopt_prepared_files()` skipped for it | a Qwen4 `.strata` tier whose engine declares `strata_on_main` must be prepared by setup.py (converted dense GGUF + pack + run config), not by `adopt`, which only looks for files that are already there |
| `toolkit.nu` | `binary` honours `STRATA_BIN` (absolute path) and `STRATA_BUILD` (`build-<name>`); `serve-native` keeps an absolute `exe` a config already names | the engine geometry differs per build; see below |
| `tools/test_strata_models_note.py` | new test: the line `strata-models.py` prints after a Qwen4 download follows `STRATA_BUILD_FLAG_READY["serve"]` | the printed sentence said "no server mode yet" long after the flag table said the engine serves |

Two things outside the diff:

- **Engine geometry is the real trap.** `build-sycl` is built with `STRATA_GEOMETRY=flash_next`, which compiles the
  Q4S (`.strata`) expert route out (`engine/sycl/CMakeLists.txt`: `STRATA_Q4S` only for `q4_lite`). Serving a
  Qwen4 `.strata` tier needs `-DSTRATA_GEOMETRY=q4_lite` (we use `build-sycl-q4` and `STRATA_BUILD=sycl-q4`). The
  released `...-sycl-port` q4-lite component we tried aborted on this chip with
  `sycl::_V1::exception: No kernel named ...repack_sk_s8...`; a JIT build of `engine/sycl` at `q4_lite` works.
  **Measured here**, not reproduced by anyone else, one box, one component version.
- **`STRATA_QWEN4_ON_MAIN=1`** (or an engine manifest declaring capability `strata_on_main`) is what switches the
  Qwen4 tier onto the main engine; `terminal/strata_control/qwen4_family.py` holds that rule.
- This box: port 8080 is held by rootlessport (podman), so Strata serves on 8090. The data dir is `$HOME`.

## Where this box stands (measured here)

- Compact tier: 31.5 GiB by the fit rule (8 GiB UMA reserve); actual resident footprint 24.70 GiB
  (13.97 GiB need + PLE-Q4 10.73), 6.19 GiB slack. Balanced would need ~41.9 GiB at 8k and does not fit;
  `--ple-io mmap` / PLE on the SSD is the only lever that makes Balanced fit.
- 32k context: loads in about 2-3 minutes. 128k: the load exceeds the 600 s start limit and is refused.
- `terminal/serve` telemetry sizes an integrated Arc from `MemTotal` and fdinfo (upstream, `docs/INTEL.md`), so the
  Monitor numbers are plausible for this chip once a launch gets that far.

## Why the patches as they stand are not an upstream PR

- Putting `b082` in `INTEL_ARC` contradicts the meaning of both tables ("discrete card that is always a card"), and
  it makes `is_integrated()` answer "discrete" for a chip whose memory is the RAM. The honest shape is an
  opt-in, e.g. `--backend sycl --allow-integrated-gpu` (or `STRATA_INTEL_IGPU=1`) that keeps the default refusal
  byte-identical, as CONTRIBUTING requires.
- `28.6` GB is a made-up size: the chip has no VRAM, and the fit rule already knows how to treat a shared pool
  (`gpu_fit`). A real change has to feed `unified_gb`, not `vram_gb`.
- Labelling `b082` as `bmg-g31` is a guess about which AOT package would run it. On Windows the SYCL packages are
  built ahead of time for `bmg-g31` only, and `feed.engine_fit_reasons()` fails closed for any other arch — so a
  Windows PR has to say which arch these chips are, not reuse B70's.
- Duplicating the id into three tables means the three tests that keep them in step must change too, and they
  currently disagree with the patch (below).
- The Qwen4 change is a special-case in `runner.py`. Upstream would more likely want `uses_main_converter()` to be
  consulted once, where "what prepares the files" is decided, instead of a second predicate.

## Test status of the checkout with these patches (measured here)

`python3 -m unittest terminal.tests.terminal.test_intel_cards_029 terminal.tools.test_setup_intel_igpu
terminal.tools.test_windows_intel_arch_0178 tools.test_strata_models_note` → 32 tests, **1 failure, 2 errors**:

- `test_windows_intel_arch_0178.test_every_catalog_card_has_a_known_arch` fails:
  `('0xb082', 'Arc B390', 'bmg-g31')` — the test pins `bmg-g31` to Arc Pro B70/B65 only. Expected with the patch;
  a PR must move this test with the change.
- `tools/test_strata_models_note.py` errors twice: `strata_models` has no `engine_note`. The test was committed
  without the change it tests — `strata-models.py:163` still prints "no server mode yet", and the `engine_note()`
  helper the test calls does not exist in this tree. Fix before any PR: either add `engine_note()` and use it at
  line 163, or drop the test.
- `test_setup_intel_igpu.py` passes: it does not currently assert anything about `0xb082`. A PR that makes an
  integrated chip usable must add the opt-in case there, and keep the default refusal covered.

Run the whole check before a merge, not the folders touched: `python3 tools/check` (see
`.github/CONTRIBUTING.md`).

## Draft issue (area prefix required)

> **[Engine] Arc B390 built into the processor (`8086:b082`): engine plans it, setup refuses it**
>
> The engine already runs an integrated Panther Lake Arc B390 — docs/INTEL_ARC.md has a measured result for
> `8086:b086` — but every route that sets the chip up stops first: sycl/setup_intel.py `intel_devices()` puts the
> id in `igpus` and `install()` fails with "Strata's Intel engine doesn't support built-in Intel graphics yet",
> `docs/INTEL_ARC.md` says so in one line, and the doc's own answer is "write a run config by hand". The Terminal
> cannot help either: `catalog.INTEL_ARC` deliberately skips ids that are not listed, so `strata launch --plan`
> sees no card.
>
> Hardware: Intel Core Ultra (Panther Lake), Arc B390 at `8086:b082`, `xe`, 30.89 GiB unified, 16 cores,
> Ubuntu, oneAPI 2026.x. Engine `strata-q4-lite 0.1.79`, Qwen3.6-35B-A3B `.strata` tier.
>
> Ask: an opt-in route for an Intel GPU that shares the RAM (a flag, not a new default), so `setup.py --backend
> sycl` and `strata launch` can set such a chip up instead of pointing the user at a hand-written config. The UMA
> planning is already there (`STRATA_UMA`, `STRATA_UMA_HEADROOM_GIB`); only the PCI-id tables and the refusal stand
> in the way.
>
> What I have: local patches (three id tables, a Qwen4 main-converter predicate, `STRATA_BUILD` in toolkit.nu) and
> one machine's numbers — 32k loads in 2-3 min, 128k exceeds the 600 s load limit, Compact resident 24.70 GiB.
> No tok/s figures; not tested on Windows; not reproducible on a second chip. Happy to turn the patches into a
> PR against an agreed shape.

## Open questions for the maintainers

1. Opt-in flag name and default (CONTRIBUTING: a new feature is opt-in, the default path stays byte-identical).
2. Which arch token `b082`/`b080`-`b083` should carry for the Windows AOT packages — `bmg-g31`, `bmg-g21`, or a
   new one.
3. Whether the iGPU should be listed with a `unified_gb` in `catalog.INTEL_ARC` or kept out of it and handled by a
   separate "shared-memory Intel GPU" path, since that table's comment exists to keep such chips out.
4. Whether the Qwen4 `.strata` prep decision should move out of `runner.py` into `qwen4_family`.

## Where the tokens are: build switches vs runtime switches (measured here)

Qwen4-35B-A3B Compact `.strata` pack, engine JIT `q4_lite` build, 3072-token prompt, 128 greedy tokens,
`--headroom 4 --expert-cache 10240` so all 10240 experts are resident, 3 runs per arm (medians). Arms that
moved decode or prompt, interleaved with a baseline run each time:

| Arm | Prefill tok/s | Decode tok/s | Note |
| --- | ---: | ---: | --- |
| baseline (engine defaults) | 510 | 29.8 | `STRATA_HC_Q8` off, MMQ auto |
| `STRATA_HC_Q8=1` | 509 | 32.2 | **+8% decode**, neutral prompt; reads the Q8_0 hyper-connections instead of BF16 copies |
| `STRATA_GR_FUSED=1` | 533 | 30.6 | +4.5% prompt, decode neutral |
| `STRATA_PREFILL_MMQ=1` | 492 | 32.0 | with `HC_Q8`: MMQ adds nothing here and costs a little prompt speed |
| `STRATA_MMVQ_KREG=1` | 569 | 24.7 | -18% decode: leave off on this device |
| `STRATA_MMVQ_A2=0 STRATA_MMVQ_WIDE_32=0` | 568 | 28.7 | the shipped matvec kernels are the fast ones |

Build switches (same pack, interleaved 1-2 runs each, so treat as +-5%):

| Build | Prefill | Decode | Note |
| --- | ---: | ---: | --- |
| JIT (default) | 480-575 | 31-33 | the fast build on Linux here |
| AOT `ptl-h` | 407-521 | 29-32 | even with JIT. Needs `ocloc` (an unpacked `intel-ocloc` deb works, no root) **and** `-DCMAKE_CXX_FLAGS=-DSTRATA_XMX_SG16=1`: `engine/sycl/CMakeLists.txt` only treats `bmg`/`lnl` as Xe2, so a `ptl` AOT build also emits SG8 `joint_matrix` kernels that ocloc rejects for Xe3 ("required subgroup size 8 ... unsupported", "Unsupported JointMatrix operation") |
| `STRATA_SYCL_I8_ESIMD=OFF` | 377-500 | 31-33 | the fused int8 ESIMD expert path is worth 10-30% of prompt speed |
| `STRATA_SYCL_NO_ONEMKL=ON` | 323-403 | 28-31 | oneMKL is worth 15-20% of prompt speed (the Windows default has no oneMKL; on Linux keep it) |
| `STRATA_SYCL_JIT_STATELESS=OFF` | 561 | 31-33 | neutral; not worth the 4 GiB-pointer exposure |

The dominant lever is not a switch at all: **expert cache size**. The same binary and prompt gave 18 tok/s decode
with 4,585 slots and 30.6 tok/s with 10,240. On a 30 GiB shared pool that number is decided by `MemAvailable` at
start, so it moves between runs (4.2k to 10.2k slots observed back to back, because the previous run's page cache
is still counted). Pin `STRATA_UMA_HEADROOM_GIB`, pin `--expert-cache`, and drop caches before a measurement round,
or the same build measures 18 and 30 tok/s an hour apart.

End to end on this box: `STRATA_PROFILE=performance` (headroom 4 GiB + `STRATA_HC_Q8=1`) is the toolkit's
recommended setting; `strata tune` re-runs the table above against the current binary and config.
