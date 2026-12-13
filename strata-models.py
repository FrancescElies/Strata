#!/usr/bin/env python3
"""Native Flash-Next model preparation using the local Strata checkout APIs."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parent
SRC = ROOT / 'terminal' if (ROOT / 'terminal' / 'setup.py').is_file() else ROOT / 'engine'
sys.path.insert(0, str(SRC))
import setup as S
from strata_cli.launch import adopt

# Only these families use the existing native pack preparation recipe.
FAMILIES = ('qwen', 'coder', 'swift')
PREFIX = {'qwen': 'qwen3.8-flash-next-ista',
          'coder': 'qwen3.8-flash-next-coder', 'swift': 'swift-1.5',
          'unsloth': 'qwen3.8-flash-next-unsloth',
          'gyro': 'qwen3.8-flash-next-gyro', 'nvfp4': 'qwen3.8-flash-next-nvfp4',
          'qwen36': 'qwen3.6-35b-a3b', 'ornith': 'ornith-1.5-35b-a3b'}


def models_root() -> Path:
    """Where model bytes live: one root shared with the llama.cpp toolkit, so a set already
    downloaded by `ai llm download` is reused through --gguf-dir instead of fetched twice."""
    return Path(os.environ.get('LLM_MODELS_ROOT') or Path.home() / 'models').expanduser()


def data_dir() -> Path:
    """Derived artifacts only (packs, run configs), never the GGUF bytes themselves."""
    return Path(os.environ.get('STRATA_DATA_DIR') or models_root() / 'strata-data').expanduser()


def shard_files(fam, model):
    """Published shard names, or None for families whose GGUF recipe lives outside setup.py."""
    try:
        return [S.model_file(fam, model, i) for i in range(1, S.model_shards(fam, model) + 1)]
    except (KeyError, TypeError):
        return None


def row_tag(row, data: Path, models: Path) -> str:
    """Keep the legacy folder/config name when one already exists, else use the catalogue name."""
    legacy = row['legacy_name']
    for p in (ROOT / f'strata-{legacy}.json', data / 'packs' / legacy,
              data / 'configs' / f'strata-{legacy}.json', data / 'models' / legacy,
              models / legacy):
        if p.exists():
            return legacy
    return row['name']


def verify_local_set(shards, fam, model, deep=False):
    """Refuse a --gguf-dir that would silently adopt another quant or a truncated shard."""
    first = shards[0]
    want = S.model_file(fam, model, 1)
    if first.name != want and S.model_quant(model).lower() not in first.name.lower():
        raise SystemExit(f'{first.name} in {first.parent} is not the {S.model_quant(model)} this entry prepares '
                         f'({want}); pick the matching catalogue row, or let it download into {first.parent}')
    pins = fam.get('sha256') or {}
    bad = [s.name for s in shards if s.name in pins and s.stat().st_size != pins[s.name][0]]
    if bad:
        raise SystemExit(f'Size mismatch for {", ".join(bad)} in {first.parent}; the checkout pins other bytes')
    if deep:
        S.check_shards(shards)


def total_ram_gib() -> float:
    return os.sysconf('SC_PAGE_SIZE') * os.sysconf('SC_PHYS_PAGES') / 2 ** 30


def unified_memory() -> bool:
    """Integrated Intel graphics share the system RAM, so a model's weights count once. A discrete
    card (its own VRAM above 2 GiB) is not unified."""
    try:
        from strata_cli.launch import adopt
    except Exception:
        return False
    if adopt.intel_driver() not in ('i915', 'xe'):
        return False
    for p in Path('/sys/class/drm').glob('card[0-9]/device/mem_info_vram_total'):
        try:
            if int(p.read_text().strip()) > 2 * 2 ** 30:
                return False
        except (OSError, ValueError):
            continue
    return True


def recommended_build() -> tuple[str, str]:
    """Strata's own fit rule picks the Strata pack for this machine (README: Compact 12 GiB,
    Balanced 24 GiB, Ultra 32 GiB). Falls back to the family default when the rule cannot answer."""
    from strata_control import qwen4_family as Q
    ram, unified = total_ram_gib(), unified_memory()
    try:
        rec = S.qwen4_fit.recommend(None, ram, unified=unified)
        build = rec['build'] if isinstance(rec, dict) else str(rec)
        if build in Q.BUILDS:
            return build, f"Strata's fit rule for {ram:.0f} GiB {'unified memory' if unified else 'RAM'}"
    except Exception:
        pass
    return Q.DEFAULT_BUILD, f"fallback for {ram:.0f} GiB RAM"


def defaults_table() -> str:
    """The README's Strata packs table, with the build that fits this machine marked."""
    from strata_control import qwen4_family as Q
    pick, why = recommended_build()
    made_for = {'Compact': '12 GiB graphics card', 'Balanced': '24 GiB graphics card',
                'Ultra': '32 GiB graphics card'}
    size = lambda n: ((Q.FILES.get(n) or (0, ''))[0] or 0) / 1e9  # noqa: E731
    lines = ['Qwen4-35B-A3B - Strata packs (pack size from the README; on disk adds the PLE table and MTP; add --vision for the Vision encoder)',
             '',
             '  Pack              Pack GB   On disk GB   Made for',
             '  ----------------  -------   ----------   ---------------------']
    for b in Q.BUILDS:
        pack = size(Q.MODEL_FILES[b])
        # Vision is not part of the default download (--vision), so it is not in "On disk".
        total = pack + size(Q.PLE_FILES[Q.DEFAULT_PLE]) + size(Q.MTP_FILE)
        mark = '  <- default' if b == pick else ''
        lines.append(f'  Strata {b:<9}  {pack:7.2f}   {total:10.2f}   {made_for.get(b, Q.BUILD_ABOUT.get(b, ""))}{mark}')
    lines += ['', f'  Default: Strata {pick} ({why})']
    return '\n'.join(lines)


def default_name() -> str:
    return f'qwen4-35b-a3b-{recommended_build()[0].lower()}'


def qwen4_download(a, row) -> None:
    """Strata's own Qwen4 packs: a `.strata` build plus the PLE table and the MTP sidecar, fetched from
    the pinned sources the upstream family module lists.  The Vision encoder (0.89 GB, 0.83 GiB resident)
    is not fetched unless asked for: on a unified pool it is the first thing to cut."""
    from strata_control import qwen4_family as Q
    build = getattr(a, 'build', None) or row['quant']
    if build not in Q.BUILDS:
        build = Q.DEFAULT_BUILD
    ple = getattr(a, 'ple', None) or Q.DEFAULT_PLE
    names = [Q.MODEL_FILES[build], Q.PLE_FILES[ple]]
    if getattr(a, 'vision', False) and not getattr(a, 'no_vision', False):
        names.append(Q.VISION_FILE)
    if not getattr(a, 'no_mtp', False):
        names.append(Q.MTP_FILE)
    models = Path(a.models_root).expanduser().resolve()
    folder = a.gguf_dir.expanduser().resolve() if a.gguf_dir else models / Q.FAMILY
    total = sum(((Q.FILES.get(n) or (0, ''))[0] or 0) for n in names) / 1e9
    print(json.dumps({'model': row['name'], 'build': build, 'ple': ple, 'folder': str(folder),
                      'files': names, 'download_gb': round(total, 2)}, indent=2), flush=True)
    if a.dry_run:
        return
    folder.mkdir(parents=True, exist_ok=True)
    free = shutil.disk_usage(folder).free / 1e9
    if free < total + 8:
        raise SystemExit(f'Need about {total + 8:.1f} GB free in {folder}; {free:.1f} GB free')
    ns = SimpleNamespace(models_dir=str(models), gguf_dir=None)
    for name in names:
        S.qwen4_fetch(ns, name, folder, own=False)
    print(f'Downloaded {len(names)} files to {folder}')
    print('Engine: strata-q4-lite (upstream component, no server mode yet): these packs are ready for the '
          'Strata app. GGUF families that this toolkit serves come from `strata download <name>`.')

def catalog():
    rows = []
    def add(family, fam, model, info, engine, supported):
        legacy = f'{family}-{model.lower()}'
        name = f'{PREFIX.get(family, family)}-{model.lower()}'
        files = shard_files(fam, model)
        try:
            pack_gb = round(sum((fam.get('sha256') or {})[f][0] for f in files) / 1e9, 2) if files else None
        except (KeyError, IndexError):
            pack_gb = None
        rows.append(dict(name=name, model=fam.get('title', family), family=family,
                         quant=model, engine=engine, native_prepare=supported,
                         download_gb=info.get('download_gb'), weight_arena_gb=info.get('arena_gb'),
                         upstream_ram_gb=info.get('ram_gb'), package_gb=pack_gb,
                         files=files, legacy_name=legacy,
                         note=('Existing native recipe; runtime fit unverified' if supported else
                               'NVIDIA only' if info.get('nvidia_only') else
                               'Native preparation not implemented for this variant'),
                         description=info.get('about', '')))
    for family, fam in S.FAMILIES.items():
        for model, info in S.MODELS.items():
            if family in info.get('families', ('qwen', 'swift')):
                supported = family in FAMILIES and not fam.get('shape') and not info.get('nvidia_only')
                add(family, fam, model, info, fam.get('shape') or 'strata', supported)
    own = getattr(S, 'OWN_PATH_FAMILIES', getattr(S, 'PREVIEW_FAMILIES', {}))
    for table, engine in ((own, 'strata-q36'),
                          (getattr(S, 'QWEN4_FAMILIES', {}), 'strata-q4-lite'),
                          (getattr(S, 'HY4_FAMILIES', {}), 'strata-hy4'),
                          (getattr(S, 'INKLING_FAMILIES', {}), 'strata-inkling'),
                          (getattr(S, 'LING32_FAMILIES', {}), 'strata-ling32')):
        for family, fam in table.items():
            for model, info in fam.get('models', {}).items():
                if any(r['family'] == family and r['quant'] == model for r in rows):
                    continue
                info = dict(info)
                if 'download_gb' not in info and isinstance(fam.get('file'), str):
                    filename = fam['file'].replace('{q}', model)
                    entry = fam.get('sha256', {}).get(filename)
                    if isinstance(entry, (tuple, list)) and isinstance(entry[0], int):
                        info['download_gb'] = round(entry[0] / 1e9, 2)
                add(family, fam, model, info, engine, False)
    # Resolve current on-disk paths once so callers (ai-tools) never recompute them.
    data, models = data_dir(), models_root()
    for r in rows:
        tag = row_tag(r, data, models)
        cfg = next((p for p in (data / 'configs' / f'strata-{tag}.json', ROOT / f'strata-{tag}.json') if p.is_file()), None)
        r.update(tag=tag, config=str(cfg) if cfg else None, configured=cfg is not None,
                 models_dir=str(models / tag), pack=str(data / 'packs' / tag),
                 data_dir=str(data), models_root=str(models))
    return sorted(rows, key=lambda r: (r['model'], r['name']))

def main():
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest='action', required=True)
    sub.add_parser('catalog')
    sub.add_parser('defaults')
    d = sub.add_parser('download')
    d.add_argument('name', nargs='?', help='Catalogue name; default: the Strata pack that fits this machine')
    d.add_argument('--build', choices=('Compact', 'Balanced', 'Ultra'), help='Strata pack tier (default: the fit rule)')
    d.add_argument('--ple', choices=('Q4', 'Q8'), help='PLE table quantization (default Q4)')
    d.add_argument('--no-mtp', action='store_true', help='Skip the MTP sidecar')
    d.add_argument('--vision', action='store_true', help='Also fetch the Vision encoder (not fetched by default)')
    d.add_argument('--no-vision', action='store_true', help='Deprecated: Vision is off unless --vision is given')
    d.add_argument('--ctx', type=int, default=8192)
    d.add_argument('--kv', choices=('int8', 'fp16'), default='int8')
    d.add_argument('--ple-io', choices=('auto', 'direct', 'ram', 'mmap'), default='mmap',
                   help='PLE table I/O in the prepared config: mmap = page-cached and evictable (default), '
                        'ram = locked in RAM, direct = always read from the drive, auto = the engine decides')
    d.add_argument('--data-dir', type=Path, default=data_dir(), help='Packs and run configs (derived artifacts)')
    d.add_argument('--models-root', type=Path, default=models_root(), help='GGUF shards; shared with the llama.cpp toolkit')
    d.add_argument('--gguf-dir', type=Path, help='Reuse the matching complete local GGUF set')
    d.add_argument('--dry-run', action='store_true')
    d.add_argument('--force-config', action='store_true')
    d.add_argument('--verify-sha', action='store_true', help='Hash every shard instead of checking pinned sizes only')
    a = p.parse_args()
    rows = catalog()
    if a.action == 'defaults':
        print(defaults_table())
        return
    if a.action == 'catalog':
        print(json.dumps(rows))
        return
    if a.name is None:
        a.name = default_name()
        print(defaults_table(), file=sys.stderr)
    row = next((r for r in rows if a.name.lower() in (r['name'], r['legacy_name'])), None)
    if row is None:
        p.error('Unknown model; run `llm strata-catalog`.')
    if row['family'] == 'qwen4-35b-a3b':
        qwen4_download(a, row)
        return
    if not row['native_prepare']:
        p.error(f"{row['model']} / {row['quant']} requires a preparation route not implemented here (engine: {row['engine']}). No files downloaded.")
    if a.ctx < 1024 or a.ctx > 32768:
        p.error('Choose context between 1024 and 32768 for this native UMA recipe')
    family, model = row['family'], row['quant']
    fam = S.FAMILIES[family]
    # Preserve existing on-disk paths and configs for legacy installations.
    legacy = row['legacy_name']
    data = a.data_dir.expanduser().resolve()
    models = a.models_root.expanduser().resolve()
    tag = row_tag(row, data, models)
    # Pre-unification installs kept the shards under data/models/<tag>: keep using them, do not move 20 GB.
    legacy_folder = data / 'models' / tag
    folder = a.gguf_dir.expanduser().resolve() if a.gguf_dir else (legacy_folder if legacy_folder.exists() else models / tag)
    pack = data / 'packs' / tag
    # Run configs are derived artifacts: out of the git checkout, next to the packs.
    cfg_path = data / 'configs' / f'strata-{tag}.json'
    binary = ROOT / 'build-sycl' / 'strata'
    shards = (S.gguf_dir_shards(folder, fam, model) if a.gguf_dir else
              [folder / S.model_file(fam, model, i) for i in range(1, S.model_shards(fam, model) + 1)])
    print(json.dumps({'model': row, 'files': [str(s) for s in shards], 'pack': str(pack),
                      'config': str(cfg_path), 'context': a.ctx, 'kv': a.kv}, indent=2), flush=True)
    if a.dry_run:
        return
    if not binary.is_file():
        p.error(f'Missing {binary}; run strata build first')
    if cfg_path.exists() and not a.force_config:
        p.error(f'{cfg_path} exists; use --force-config to replace it (backup retained)')
    if a.gguf_dir:
        if not all(s.is_file() for s in shards):
            p.error('Local GGUF set is incomplete; see the listed paths')
        verify_local_set(shards, fam, model, a.verify_sha)
    else:
        folder.mkdir(parents=True, exist_ok=True)
        # Upstream resumable downloader, pinned URLs and verification routines.
        # The shard-2 hardlink scan looks across sibling model folders, so give it the shared root.
        opts = SimpleNamespace(models_dir=str(models))
        present = sum(s.stat().st_size for s in shards if s.is_file()) / 1e9
        partial = sum(s.with_name(s.name + '.part').stat().st_size for s in shards if not s.is_file() and s.with_name(s.name + '.part').is_file()) / 1e9
        need = max(0, (row['download_gb'] or 0) - present - partial) + 8
        if shutil.disk_usage(folder).free / 1e9 < need:
            p.error(f'Need approximately {need:.1f} GB free for remaining download and packing')
        if hasattr(S, 'fetch_gguf_shards'):
            S.fetch_gguf_shards(opts, family, fam, model, shards, folder)
        else:
            for s in shards:
                S.download(S.model_hf(fam, model) + s.name, s)
        S.check_shards(shards)
    # The documented pack-only entry point does not detect GPUs or build an engine.
    subprocess.run([sys.executable, str(SRC / 'setup.py'), '--prepare-pack', str(pack),
                    '--gguf-dir', str(folder), '--family', family, '--model', model], check=True, cwd=ROOT)
    notes = []
    cfg, problems = adopt.plan(family=family, model=model, model_dir=folder, data_dir=data,
                               src=SRC, context=a.ctx, kv=a.kv, model_name=tag,
                               family_def=fam, log=data / f'{tag}.log', backend='sycl',
                               vram_gb=0.0, notes=notes, pack_name=tag)
    if cfg is None:
        p.error('; '.join(problems))
    if cfg.get('exe') != 'component:strata-engine':
        p.error(f'Unexpected engine {cfg.get("exe")}; refusing to use wrong binary')
    args = cfg['args']
    for flag in ('--resident-experts', '--mmap-experts', '--stream-experts'):
        while flag in args:
            args.remove(flag)
    if '--kv-resident' in args:
        i = args.index('--kv-resident'); del args[i:i+2]
    args.append('--stream-experts')
    # The PLE table (10.7 GiB on Qwen4) is the one big resident the engine can do without: `--ple-io mmap`
    # keeps it in page cache, unlocked, so its pages are evictable instead of pinned (the lock buys 2-3% of
    # prompt speed) and the RAM headroom stays with the experts and the K/V.  `auto` would lock it here.
    ple_io = getattr(a, 'ple_io', None) or 'mmap'
    if '--ple-io' not in args:
        args.extend(['--ple-io', ple_io])
    cfg.update(exe=str(binary), parallel=1, host='127.0.0.1', port=8080)
    cfg['env'] = {**cfg.get('env', {}), 'STRATA_UMA':'1',
                  # 4 GiB of UMA headroom (the fit rule assumes 8, which this class of pool never has);
                  # the SYCL cache is persisted so a restart does not reJIT every kernel.
                  'STRATA_UMA_HEADROOM_GIB':os.environ.get('STRATA_UMA_HEADROOM_GIB','4'),
                  'ONEAPI_DEVICE_SELECTOR':'level_zero:gpu', 'SYCL_CACHE_PERSISTENT':'1',
                  'STRATA_VERIFY_DEVICE_PLAN':'1', 'ZES_ENABLE_SYSMAN':'1'}
    cfg_path.parent.mkdir(parents=True, exist_ok=True)
    if cfg_path.exists():
        shutil.copy2(cfg_path, cfg_path.with_suffix('.json.bak'))
    temp = cfg_path.with_suffix('.json.tmp')
    temp.write_text(json.dumps(cfg, indent=2) + '\n')
    temp.replace(cfg_path)
    for note in notes:
        print(note)
    stale = ROOT / f'strata-{tag}.json'
    if stale.exists():
        print(f'Note: legacy config left in the checkout ({stale}); the toolkit now reads {cfg_path}')
    print(f'Prepared: {cfg_path}\nStart: ai llm strata {cfg_path}')

if __name__ == '__main__':
    main()
