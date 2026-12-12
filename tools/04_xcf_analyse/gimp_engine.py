# -*- coding: utf-8 -*-
"""
ctools 04_xcf_analyse – Modulare GIMP 3 Headless-Engine (Python-Fu)
Wird ausschließlich über gimp-console-3.x.exe aufgerufen.
Unterstützt:
  1) modify_xcf     – Ebenen auf Bildgröße zuschneiden, leere Ebenen löschen,
                      Farbtiefe & ICC-Profil umstellen, DPI setzen (atomar + .bak)
  2) export_profile – Profil-basierter Multi-Format-Export in einem einzigen Durchlauf pro XCF
"""

import glob
import json
import os
import shutil
import subprocess
import sys
import time
import traceback

import gi
gi.require_version('Gimp', '3.0')
from gi.repository import Gimp, Gio

try:
    sys.stdout.reconfigure(encoding='utf-8')
except Exception:
    pass


def emit(event_dict):
    sys.stdout.write('CTOOLS_EVENT:' + json.dumps(event_dict, ensure_ascii=False) + '\n')
    sys.stdout.flush()


def emit_log(text, level='info'):
    emit({'type': 'log', 'level': level, 'text': text})


def emit_progress(percent, text):
    emit({'type': 'progress', 'percent': int(percent), 'text': text})


PRECISION_MAP = {
    'u8_linear':      Gimp.Precision.U8_LINEAR,
    'u8_non_linear':  Gimp.Precision.U8_NON_LINEAR,
    'u16_linear':     Gimp.Precision.U16_LINEAR,
    'u16_non_linear': Gimp.Precision.U16_NON_LINEAR,
    'u32_linear':     Gimp.Precision.U32_LINEAR,
    'u32_non_linear': Gimp.Precision.U32_NON_LINEAR,
}


def get_xcf_stem(path):
    name = os.path.basename(path)
    low = name.lower()
    if low.endswith('.xcf.gz'):
        return name[:-7]
    if low.endswith('.xcf'):
        return name[:-4]
    return os.path.splitext(name)[0]


def verify_xcf_file(path):
    if not os.path.isfile(path):
        return False
    sz = os.path.getsize(path)
    if sz < 32:
        return False
    if path.lower().endswith('.xcf.gz'):
        import gzip
        try:
            with gzip.open(path, 'rb') as gf:
                hdr = gf.read(14)
                return hdr.startswith(b'gimp xcf')
        except Exception:
            return False
    else:
        with open(path, 'rb') as f:
            hdr = f.read(14)
            return hdr.startswith(b'gimp xcf')


def unique_backup_path(src_path):
    cand = src_path + '.bak'
    if not os.path.exists(cand):
        return cand
    idx = 1
    while True:
        cand = f"{src_path}.bak{idx}"
        if not os.path.exists(cand):
            return cand
        idx += 1


def unique_output_path(target_path, allow_overwrite=False):
    if allow_overwrite or not os.path.exists(target_path):
        return target_path
    base, ext = os.path.splitext(target_path)
    idx = 1
    while True:
        cand = f"{base}_{idx}{ext}"
        if not os.path.exists(cand):
            return cand
        idx += 1


def count_non_group_layers(container):
    items = container.get_layers() if isinstance(container, Gimp.Image) else container.get_children()
    total = 0
    for it in items:
        if it.is_group_layer():
            total += count_non_group_layers(it)
        else:
            total += 1
    return total


def is_layer_completely_empty(lyr):
    lw, lh = lyr.get_width(), lyr.get_height()
    if lw <= 0 or lh <= 0:
        return True
    if not lyr.has_alpha():
        return False
    res = lyr.histogram(Gimp.HistogramChannel.ALPHA, 0.0, 0.00001)
    # res = (success, mean, std_dev, median, pixels, count, percentile)
    if not res[0]:
        return False
    pixels = res[4]
    zero_count = res[5]
    return pixels > 0 and abs(pixels - zero_count) < 0.5


def delete_empty_recursive(img, container, state):
    items = list(container.get_layers() if isinstance(container, Gimp.Image) else container.get_children())
    for lyr in items:
        if lyr.is_group_layer():
            delete_empty_recursive(img, lyr, state)
            if len(lyr.get_children()) == 0:
                lname = lyr.get_name()
                img.remove_layer(lyr)
                state['deleted'].append(f"[Gruppe] {lname}")
        else:
            if state['remaining_non_group'] <= 1:
                continue
            if is_layer_completely_empty(lyr):
                lname = lyr.get_name()
                img.remove_layer(lyr)
                state['remaining_non_group'] -= 1
                state['deleted'].append(lname)


def crop_oversized_recursive(img, container, state):
    iw, ih = img.get_width(), img.get_height()
    items = list(container.get_layers() if isinstance(container, Gimp.Image) else container.get_children())
    for lyr in items:
        if lyr.is_group_layer():
            crop_oversized_recursive(img, lyr, state)
            continue
        if lyr.is_text_layer():
            continue
        lw, lh = lyr.get_width(), lyr.get_height()
        offs = lyr.get_offsets()
        ox, oy = (offs[1], offs[2]) if len(offs) == 3 else (offs[0], offs[1])
        if ox < 0 or oy < 0 or (ox + lw) > iw or (oy + lh) > ih:
            ix0 = max(0, ox)
            iy0 = max(0, oy)
            ix1 = min(iw, ox + lw)
            iy1 = min(ih, oy + lh)
            if ix1 > ix0 and iy1 > iy0:
                nw = ix1 - ix0
                nh = iy1 - iy0
                lyr.resize(nw, nh, ox - ix0, oy - iy0)
                state['cropped'].append(f"{lyr.get_name()} ({lw}×{lh} → {nw}×{nh})")
            else:
                state['off_canvas'].append(lyr.get_name())


def resolve_rgb_profile(profile_spec):
    if not profile_spec or profile_spec == 'keep':
        return None
    if profile_spec == 'srgb':
        return Gimp.ColorProfile.new_rgb_srgb()
    if profile_spec == 'srgb_linear':
        return Gimp.ColorProfile.new_rgb_srgb_linear()
    if profile_spec == 'adobe_rgb':
        return Gimp.ColorProfile.new_rgb_adobe()
    if profile_spec.startswith('file:'):
        icc_path = profile_spec[5:]
        if os.path.isfile(icc_path):
            return Gimp.ColorProfile.new_from_file(Gio.File.new_for_path(icc_path))
    return None


def find_cmyk_icc(job):
    explicit = job.get('cmyk_icc_path', '')
    if explicit and os.path.isfile(explicit):
        return explicit
    tool_dir = job.get('tool_dir', '')
    candidates = []
    if tool_dir:
        candidates.extend([
            os.path.join(tool_dir, 'Profiles', 'ISOcoated_v2_eci.icc'),
            os.path.join(tool_dir, 'Profiles', 'ISOcoated_v2_300_eci.icc'),
        ])
    win_color = r'C:\Windows\System32\spool\drivers\color'
    candidates.extend([
        os.path.join(win_color, 'ISOcoated_v2_eci.icc'),
        os.path.join(win_color, 'ISOcoated_v2_300_eci.icc'),
    ])
    for c in candidates:
        if os.path.isfile(c):
            return c
    return None


def find_ghostscript(job):
    explicit = str(job.get('gs_exe', '') or '').strip()
    if explicit and os.path.isfile(explicit):
        return explicit
    env_gs = os.environ.get('GS_EXE', '').strip()
    if env_gs and os.path.isfile(env_gs):
        return env_gs
    matches = sorted(
        glob.glob(r'C:\Program Files\gs\*\bin\gswin64c.exe') +
        glob.glob(r'C:\Program Files (x86)\gs\*\bin\gswin32c.exe'),
        reverse=True
    )
    for m in matches:
        if os.path.isfile(m):
            return m
    return shutil.which('gswin64c.exe') or shutil.which('gswin64c')


def convert_pdf_to_cmyk(gs_exe, src_rgb_pdf, dst_cmyk_pdf, icc_path, render_intent=1):
    read_allow = f"{src_rgb_pdf};{icc_path}"
    cmd = [
        gs_exe,
        '-dSAFER',
        f'--permit-file-read={read_allow}',
        f'--permit-file-write={dst_cmyk_pdf}',
        '-dBATCH',
        '-dNOPAUSE',
        '-dNOPROMPT',
        '-sDEVICE=pdfwrite',
        '-dCompatibilityLevel=1.7',
        '-sColorConversionStrategy=CMYK',
        f'-sOutputICCProfile={icc_path}',
        f'-dRenderIntent={int(render_intent)}',
        '-dBlackPtComp=1',
        '-dAutoFilterColorImages=false',
        '-dColorImageFilter=/FlateEncode',
        '-dAutoFilterGrayImages=false',
        '-dGrayImageFilter=/FlateEncode',
        '-dPassThroughJPEGImages=false',
        f'-sOutputFile={dst_cmyk_pdf}',
        src_rgb_pdf,
    ]
    creationflags = getattr(subprocess, 'CREATE_NO_WINDOW', 0)
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, creationflags=creationflags)
    if proc.returncode != 0 or not os.path.isfile(dst_cmyk_pdf) or os.path.getsize(dst_cmyk_pdf) < 100:
        err_out = (proc.stderr or proc.stdout or b'').decode('utf-8', errors='replace').strip()
        raise RuntimeError(f"Ghostscript CMYK-PDF-Konvertierung fehlgeschlagen (Exit {proc.returncode}): {err_out}")


def move_with_retry(src, dst, use_replace=False):
    last_err = None
    for attempt in range(6):
        try:
            if use_replace:
                os.replace(src, dst)
            else:
                shutil.move(src, dst)
            return
        except PermissionError as ex:
            last_err = ex
            time.sleep(0.25)
    raise last_err


def run_modify_xcf(job):
    files = job.get('files', [])
    if isinstance(files, str):
        files = [files]
    do_crop = bool(job.get('crop_oversized', False))
    do_empty = bool(job.get('delete_empty', False))
    prec_key = job.get('precision', 'keep')
    prof_key = job.get('color_profile', 'keep')
    target_dpi = float(job.get('dpi', 0) or 0)
    keep_backup = bool(job.get('keep_backup', True))

    ok_count = 0
    skip_count = 0
    err_count = 0
    saved_bytes = 0

    total = max(1, len(files))
    for idx, src_path in enumerate(files, start=1):
        pct = int(round(((idx - 1) * 100.0) / total))
        fname = os.path.basename(src_path)
        emit_progress(pct, f"GIMP bearbeitet ({idx}/{len(files)}): {fname}")

        if not os.path.isfile(src_path):
            err_count += 1
            emit_log(f"[{idx}/{len(files)}] Datei nicht gefunden: {src_path}", 'warn')
            continue

        orig_size = os.path.getsize(src_path)
        img = None
        tmp_path = None
        try:
            img = Gimp.file_load(Gimp.RunMode.NONINTERACTIVE, Gio.File.new_for_path(src_path))
            changes = []

            # 1. Leere Ebenen löschen
            if do_empty:
                st_empty = {'deleted': [], 'remaining_non_group': count_non_group_layers(img)}
                delete_empty_recursive(img, img, st_empty)
                if st_empty['deleted']:
                    changes.append(f"{len(st_empty['deleted'])} leere Ebene(n) gelöscht")

            # 2. Übergroße Ebenen auf Bildgröße zuschneiden
            if do_crop:
                st_crop = {'cropped': [], 'off_canvas': []}
                crop_oversized_recursive(img, img, st_crop)
                if st_crop['cropped']:
                    changes.append(f"{len(st_crop['cropped'])} Ebene(n) auf Leinwand zugeschnitten")
                if st_crop['off_canvas']:
                    emit_log(f"  Hinweis ({fname}): Ebene komplett außerhalb der Leinwand übersprungen: {', '.join(st_crop['off_canvas'])}", 'info')

            # 3. Farbtiefe ändern
            if prec_key and prec_key != 'keep' and prec_key in PRECISION_MAP:
                target_prec = PRECISION_MAP[prec_key]
                if img.get_base_type() == Gimp.ImageBaseType.INDEXED and target_prec != Gimp.Precision.U8_NON_LINEAR:
                    img.convert_rgb()
                    changes.append("Indiziert → RGB")
                if img.get_precision() != target_prec:
                    img.convert_precision(target_prec)
                    changes.append(f"Farbtiefe → {prec_key}")

            # 4. ICC-Farbprofil konvertieren
            if prof_key and prof_key != 'keep' and img.get_base_type() == Gimp.ImageBaseType.RGB:
                prof_obj = resolve_rgb_profile(prof_key)
                if prof_obj is not None:
                    img.convert_color_profile(prof_obj, Gimp.ColorRenderingIntent.RELATIVE_COLORIMETRIC, True)
                    changes.append(f"Farbprofil → {prof_key}")

            # 5. DPI setzen (ohne Skalierung der Pixel)
            if target_dpi > 0:
                res = img.get_resolution()
                rx, ry = (res[1], res[2]) if len(res) == 3 else (res[0], res[1])
                if abs(rx - target_dpi) > 0.05 or abs(ry - target_dpi) > 0.05:
                    img.set_resolution(target_dpi, target_dpi)
                    changes.append(f"DPI → {int(round(target_dpi))}")

            if not changes:
                skip_count += 1
                emit_log(f"[{idx}/{len(files)}] Übersprungen (bereits optimal): {fname}", 'info')
                continue

            ext_suffix = '.xcf.gz' if src_path.lower().endswith('.xcf.gz') else '.xcf'
            tmp_path = os.path.join(os.path.dirname(src_path), f".ctools_tmp_{os.getpid()}_{idx}{ext_suffix}")
            if os.path.exists(tmp_path):
                os.remove(tmp_path)

            ok_save = Gimp.file_save(Gimp.RunMode.NONINTERACTIVE, img, Gio.File.new_for_path(tmp_path), None)
            # Bild vor dem Umbenennen schließen, damit Windows-Dateihandles garantiert frei sind
            img.delete()
            img = None
            if not ok_save or not verify_xcf_file(tmp_path):
                raise RuntimeError("GIMP-Speicherung ergab keine gültige XCF-Datei – Original bleibt unberührt.")

            new_size = os.path.getsize(tmp_path)
            if keep_backup:
                bak_path = unique_backup_path(src_path)
                move_with_retry(src_path, bak_path, use_replace=False)
                move_with_retry(tmp_path, src_path, use_replace=False)
                tmp_path = None
            else:
                move_with_retry(tmp_path, src_path, use_replace=True)
                tmp_path = None

            saved_bytes += (orig_size - new_size)
            ok_count += 1
            diff_mb = (new_size - orig_size) / (1024.0 * 1024.0)
            emit_log(
                f"[{idx}/{len(files)}] OK: {fname} ({', '.join(changes)}) | Δ {diff_mb:+.1f} MB"
                + (" (.bak angelegt)" if keep_backup else ""),
                'ok'
            )
        except Exception as ex:
            err_count += 1
            emit_log(f"[{idx}/{len(files)}] Fehler bei {fname}: {ex}", 'error')
            if tmp_path and os.path.exists(tmp_path):
                try:
                    os.remove(tmp_path)
                except Exception:
                    pass
        finally:
            if img is not None:
                try:
                    img.delete()
                except Exception:
                    pass

    return {
        'ok_count': ok_count,
        'skip_count': skip_count,
        'err_count': err_count,
        'saved_bytes': saved_bytes,
    }


def export_single_target(pdb, master_img, src_path, target, job, cmyk_icc, target_idx=0):
    fmt = str(target.get('format', 'png')).lower().strip('.')
    suffix = str(target.get('suffix', ''))
    subfolder = str(target.get('subfolder', '') or '').strip('/\\')
    target_out = str(target.get('output_dir', '') or '').strip()
    if not target_out:
        ft_map = job.get('file_target_dirs') or {}
        per_file = ft_map.get(src_path) or ft_map.get(src_path.lower())
        if isinstance(per_file, list) and target_idx < len(per_file):
            target_out = str(per_file[target_idx] or '').strip()
    custom_out = target_out if target_out else str(job.get('custom_output_dir', '') or '').strip()
    allow_overwrite = bool(job.get('overwrite_exports', False))

    base_root = custom_out if custom_out else os.path.dirname(src_path)
    out_dir = os.path.join(base_root, subfolder) if subfolder else base_root
    os.makedirs(out_dir, exist_ok=True)

    ext_map = {'tiff': '.tif', 'tif': '.tif', 'jpeg': '.jpg', 'jpg': '.jpg', 'png': '.png', 'webp': '.webp', 'pdf': '.pdf'}
    ext = ext_map.get(fmt, '.' + fmt)
    stem = get_xcf_stem(src_path)
    out_path = unique_output_path(os.path.join(out_dir, f"{stem}{suffix}{ext}"), allow_overwrite=allow_overwrite)

    work = master_img.duplicate()
    try:
        color_mode = str(target.get('color_mode', 'srgb')).lower()
        want_cmyk = color_mode.startswith('cmyk')
        want_flatten = bool(target.get('flatten', False)) or fmt in ('jpg', 'jpeg') or want_cmyk

        if work.get_base_type() == Gimp.ImageBaseType.INDEXED:
            work.convert_rgb()

        if want_flatten:
            work.flatten()
        else:
            work.merge_visible_layers(Gimp.MergeType.CLIP_TO_IMAGE)

        # Optional: Beschnitt-Abzug & automatische Klappkarten-Vorderseite (nur auf Export-Kopie!)
        trim_bleed_mm = float(target.get('trim_bleed_mm', 0) or 0)
        auto_front_page = bool(target.get('auto_front_page', False))
        if trim_bleed_mm > 0 or auto_front_page:
            cur_w, cur_h = work.get_width(), work.get_height()
            res_ok, rx, ry = work.get_resolution()
            img_dpi = float(rx) if (res_ok and rx and rx >= 150.0) else float(target.get('dpi', 300.0) or 300.0)
            w_mm = cur_w * 25.4 / img_dpi
            h_mm = cur_h * 25.4 / img_dpi
            bleed_mm = trim_bleed_mm if trim_bleed_mm > 0 else 2.0
            bleed_px = int(round(bleed_mm / 25.4 * img_dpi))

            # Offene DIN-A6-Klappkarte (214x152 mm +/- 3 mm): rechts liegt Vorderseite, links am Falz kein Beschnitt
            if auto_front_page and abs(w_mm - 214.0) <= 3.0 and abs(h_mm - 152.0) <= 3.0:
                crop_x = cur_w // 2
                crop_y = bleed_px
                crop_w = (cur_w - crop_x) - bleed_px
                crop_h = cur_h - 2 * bleed_px
                if crop_w > 100 and crop_h > 100:
                    work.crop(crop_w, crop_h, crop_x, crop_y)
                    emit_log(f"  Klappkarte Vorderseite & {bleed_mm:g} mm Beschnitt entfernt: {cur_w}×{cur_h} → {crop_w}×{crop_h} px", 'info')
            elif trim_bleed_mm > 0 and bleed_px > 0:
                crop_x = bleed_px
                crop_y = bleed_px
                crop_w = cur_w - 2 * bleed_px
                crop_h = cur_h - 2 * bleed_px
                if crop_w > 100 and crop_h > 100:
                    work.crop(crop_w, crop_h, crop_x, crop_y)
                    emit_log(f"  Beschnitt {bleed_mm:g} mm entfernt: {cur_w}×{cur_h} → {crop_w}×{crop_h} px", 'info')

        # Proportional scaling (only downscale)
        max_side = int(target.get('max_long_side', 0) or 0)
        if max_side > 0:
            w, h = work.get_width(), work.get_height()
            cur_max = max(w, h)
            if cur_max > max_side:
                scale = float(max_side) / float(cur_max)
                nw = max(1, int(round(w * scale)))
                nh = max(1, int(round(h * scale)))
                Gimp.context_set_interpolation(Gimp.InterpolationType.NOHALO)
                work.scale(nw, nh)

        # DPI
        dpi = float(target.get('dpi', 0) or 0)
        if dpi > 0:
            work.set_resolution(dpi, dpi)

        # Bit depth
        bd = int(target.get('bit_depth', 8) or 8)
        target_prec = Gimp.Precision.U16_NON_LINEAR if bd == 16 else Gimp.Precision.U8_NON_LINEAR
        if work.get_precision() != target_prec:
            work.convert_precision(target_prec)

        # Color profile / CMYK simulation
        use_cmyk = False
        if want_cmyk:
            if work.get_base_type() != Gimp.ImageBaseType.RGB:
                work.convert_rgb()
            work.convert_color_profile(
                Gimp.ColorProfile.new_rgb_srgb(),
                Gimp.ColorRenderingIntent.RELATIVE_COLORIMETRIC,
                True
            )
            if cmyk_icc and os.path.isfile(cmyk_icc):
                work.set_simulation_profile_from_file(Gio.File.new_for_path(cmyk_icc))
                work.set_simulation_intent(Gimp.ColorRenderingIntent.RELATIVE_COLORIMETRIC)
                work.set_simulation_bpc(True)
                use_cmyk = True
            else:
                emit_log("  Warnung: ISOcoated_v2 ICC-Profil nicht gefunden – Export erfolgt in sRGB!", 'warn')
        elif work.get_base_type() == Gimp.ImageBaseType.RGB:
            prof = resolve_rgb_profile(color_mode)
            if prof is not None:
                work.convert_color_profile(prof, Gimp.ColorRenderingIntent.RELATIVE_COLORIMETRIC, True)

        gfile = Gio.File.new_for_path(out_path)
        if fmt in ('tif', 'tiff'):
            proc = pdb.lookup_procedure('file-tiff-export')
            cfg = proc.create_config()
            cfg.set_property('run-mode', Gimp.RunMode.NONINTERACTIVE)
            cfg.set_property('image', work)
            cfg.set_property('file', gfile)
            cfg.set_property('compression', str(target.get('tiff_compression', 'lzw')))
            cfg.set_property('cmyk', use_cmyk)
            cfg.set_property('save-transparent-pixels', not want_flatten)
            cfg.set_property('include-color-profile', True)
            res = proc.run(cfg)
        elif fmt in ('jpg', 'jpeg'):
            proc = pdb.lookup_procedure('file-jpeg-export')
            cfg = proc.create_config()
            q = float(target.get('quality', 92))
            if q > 1.0:
                q = q / 100.0
            cfg.set_property('run-mode', Gimp.RunMode.NONINTERACTIVE)
            cfg.set_property('image', work)
            cfg.set_property('file', gfile)
            cfg.set_property('quality', max(0.1, min(1.0, q)))
            cfg.set_property('optimize', True)
            cfg.set_property('progressive', not use_cmyk)
            cfg.set_property('cmyk', use_cmyk)
            cfg.set_property('include-color-profile', True)
            res = proc.run(cfg)
        elif fmt == 'png':
            proc = pdb.lookup_procedure('file-png-export')
            cfg = proc.create_config()
            png_fmt = 'rgba16' if (bd == 16 and not want_flatten) else ('rgb16' if bd == 16 else 'auto')
            cfg.set_property('run-mode', Gimp.RunMode.NONINTERACTIVE)
            cfg.set_property('image', work)
            cfg.set_property('file', gfile)
            cfg.set_property('compression', 9)
            cfg.set_property('phys', True)
            cfg.set_property('format', png_fmt)
            cfg.set_property('include-color-profile', True)
            res = proc.run(cfg)
        elif fmt == 'webp':
            proc = pdb.lookup_procedure('file-webp-export')
            cfg = proc.create_config()
            cfg.set_property('run-mode', Gimp.RunMode.NONINTERACTIVE)
            cfg.set_property('image', work)
            cfg.set_property('file', gfile)
            cfg.set_property('lossless', bool(target.get('webp_lossless', False)))
            cfg.set_property('quality', float(target.get('quality', 88.0)))
            cfg.set_property('alpha-quality', 100.0)
            cfg.set_property('include-color-profile', True)
            res = proc.run(cfg)
        elif fmt == 'pdf':
            proc = pdb.lookup_procedure('file-pdf-export')
            cfg = proc.create_config()
            cfg.set_property('run-mode', Gimp.RunMode.NONINTERACTIVE)
            cfg.set_property('image', work)
            cfg.set_property('ignore-hidden', True)
            cfg.set_property('apply-masks', True)
            cfg.set_property('vectorize', True)
            cfg.set_property('convert-text-layers', True)

            if want_cmyk:
                gs_exe = find_ghostscript(job)
                if not gs_exe:
                    raise RuntimeError("Ghostscript (gswin64c.exe) wurde nicht gefunden – erforderlich für CMYK-PDF-Export.")
                if not cmyk_icc or not os.path.isfile(cmyk_icc):
                    raise RuntimeError("CMYK-ICC-Profil (ISOcoated_v2_eci.icc) wurde nicht gefunden – erforderlich für CMYK-PDF-Export.")
                tmp_rgb_pdf = os.path.join(out_dir, f".ctools_tmp_rgb_{os.getpid()}.pdf")
                try:
                    if os.path.exists(tmp_rgb_pdf):
                        os.remove(tmp_rgb_pdf)
                    cfg.set_property('file', Gio.File.new_for_path(tmp_rgb_pdf))
                    res = proc.run(cfg)
                    status = res.index(0)
                    if status != Gimp.PDBStatusType.SUCCESS or not os.path.isfile(tmp_rgb_pdf):
                        raise RuntimeError(f"GIMP RGB-PDF-Zwischenexport fehlgeschlagen (Status={status})")
                    intent_str = str(target.get('render_intent', 'relative')).lower()
                    intent_code = 0 if intent_str == 'perceptual' else 1
                    convert_pdf_to_cmyk(gs_exe, tmp_rgb_pdf, out_path, cmyk_icc, render_intent=intent_code)
                    return out_path
                finally:
                    if os.path.exists(tmp_rgb_pdf):
                        try:
                            os.remove(tmp_rgb_pdf)
                        except Exception:
                            pass
            else:
                cfg.set_property('file', gfile)
                res = proc.run(cfg)
        else:
            raise RuntimeError(f"Unbekanntes Zielformat: {fmt}")

        status = res.index(0)
        if status != Gimp.PDBStatusType.SUCCESS or not os.path.isfile(out_path):
            raise RuntimeError(f"GIMP Export fehlgeschlagen ({fmt}, Status={status})")

        return out_path
    finally:
        try:
            work.delete()
        except Exception:
            pass


def run_export_profile(job):
    files = job.get('files', [])
    if isinstance(files, str):
        files = [files]
    profile = job.get('profile', {})
    targets = profile.get('targets', [])
    if isinstance(targets, dict):
        targets = [targets]
    if not targets:
        raise RuntimeError("Das gewählte Export-Profil enthält keine Zielformate.")

    pdb = Gimp.get_pdb()
    cmyk_icc = find_cmyk_icc(job)
    ok_files = 0
    err_files = 0
    exported_paths = []

    total = max(1, len(files))
    for idx, src_path in enumerate(files, start=1):
        pct = int(round(((idx - 1) * 100.0) / total))
        fname = os.path.basename(src_path)
        emit_progress(pct, f"Exportiere ({idx}/{len(files)}): {fname} ({len(targets)} Format(e))")

        if not os.path.isfile(src_path):
            err_files += 1
            emit_log(f"[{idx}/{len(files)}] Datei fehlt: {src_path}", 'warn')
            continue

        img = None
        try:
            img = Gimp.file_load(Gimp.RunMode.NONINTERACTIVE, Gio.File.new_for_path(src_path))
            made = []
            for t_idx, tgt in enumerate(targets):
                out_p = export_single_target(pdb, img, src_path, tgt, job, cmyk_icc, target_idx=t_idx)
                made.append(os.path.basename(out_p))
                exported_paths.append(out_p)
            ok_files += 1
            emit_log(f"[{idx}/{len(files)}] Export OK ({fname}) → {', '.join(made)}", 'ok')
        except Exception as ex:
            err_files += 1
            emit_log(f"[{idx}/{len(files)}] Export-Fehler bei {fname}: {ex}", 'error')
        finally:
            if img is not None:
                try:
                    img.delete()
                except Exception:
                    pass

    return {
        'ok_count': ok_files,
        'err_count': err_files,
        'exported_total': len(exported_paths),
        'exported_paths': exported_paths,
    }


INTERP_MAP = {
    'nohalo': Gimp.InterpolationType.NOHALO,
    'lohalo': Gimp.InterpolationType.LOHALO,
    'cubic':  Gimp.InterpolationType.CUBIC,
    'linear': Gimp.InterpolationType.LINEAR,
    'none':   Gimp.InterpolationType.NONE,
}


def run_scale_xcf(job):
    src_path = str(job.get('file', '') or '')
    if not src_path or not os.path.isfile(src_path):
        raise RuntimeError(f"Datei nicht gefunden: {src_path}")

    target_w = int(job.get('target_width', 0) or 0)
    target_h = int(job.get('target_height', 0) or 0)
    target_dpi = float(job.get('target_dpi', 300.0) or 300.0)
    interp_key = str(job.get('interpolation', 'nohalo') or 'nohalo').lower()
    output_mode = str(job.get('output_mode', '') or '').lower()
    if not output_mode:
        output_mode = 'xcf_copy' if bool(job.get('save_as_copy', True)) else 'xcf_overwrite'
    export_fmt = str(job.get('export_format', 'png') or 'png').lower()
    copy_suffix = str(job.get('copy_suffix', '_skaliert') or '_skaliert')
    keep_backup = bool(job.get('keep_backup', True))

    if target_w <= 0 or target_h <= 0:
        raise RuntimeError("Ungültige Zielmaße für Skalierung.")

    fname = os.path.basename(src_path)
    emit_progress(15, f"Öffne {fname} in GIMP 3…")

    img = None
    tmp_path = None
    try:
        img = Gimp.file_load(Gimp.RunMode.NONINTERACTIVE, Gio.File.new_for_path(src_path))
        orig_w, orig_h = img.get_width(), img.get_height()

        interp_enum = INTERP_MAP.get(interp_key, Gimp.InterpolationType.NOHALO)
        Gimp.context_set_interpolation(interp_enum)

        emit_progress(45, f"Skaliere {orig_w}×{orig_h} → {target_w}×{target_h} px ({interp_key})…")
        if orig_w != target_w or orig_h != target_h:
            img.scale(target_w, target_h)
        if target_dpi > 0:
            img.set_resolution(target_dpi, target_dpi)

        if output_mode == 'export':
            emit_progress(75, f"Exportiere als {export_fmt.upper()}…")
            pdb = Gimp.get_pdb()
            target_cfg = {
                'format': export_fmt,
                'suffix': copy_suffix,
                'subfolder': '',
                'dpi': target_dpi,
                'bit_depth': 8,
                'flatten': (export_fmt in ('jpg', 'jpeg')),
                'color_mode': 'srgb',
                'quality': 92 if export_fmt in ('jpg', 'jpeg') else 90,
                'tiff_compression': 'lzw',
            }
            out_path = export_single_target(pdb, img, src_path, target_cfg, job, None)
            img.delete()
            img = None
            emit_log(f"Skaliert & exportiert ({export_fmt.upper()}): {os.path.basename(out_path)} ({orig_w}×{orig_h} → {target_w}×{target_h} px @ {int(round(target_dpi))} dpi, {interp_key})", 'ok')
            return {'output_path': out_path, 'orig_w': orig_w, 'orig_h': orig_h, 'target_w': target_w, 'target_h': target_h, 'output_mode': 'export'}

        ext_suffix = '.xcf.gz' if src_path.lower().endswith('.xcf.gz') else '.xcf'
        emit_progress(75, "Speichere skalierte XCF…")

        if output_mode == 'xcf_copy':
            stem = get_xcf_stem(src_path)
            out_path = unique_output_path(os.path.join(os.path.dirname(src_path), f"{stem}{copy_suffix}{ext_suffix}"), allow_overwrite=False)
            ok_save = Gimp.file_save(Gimp.RunMode.NONINTERACTIVE, img, Gio.File.new_for_path(out_path), None)
            img.delete()
            img = None
            if not ok_save or not verify_xcf_file(out_path):
                raise RuntimeError("GIMP-Speicherung der skalierten Kopie ergab keine gültige XCF-Datei.")
            emit_log(f"Skaliert (XCF-Kopie): {os.path.basename(out_path)} ({orig_w}×{orig_h} → {target_w}×{target_h} px @ {int(round(target_dpi))} dpi, {interp_key})", 'ok')
            return {'output_path': out_path, 'orig_w': orig_w, 'orig_h': orig_h, 'target_w': target_w, 'target_h': target_h, 'output_mode': 'xcf_copy'}
        else:
            tmp_path = os.path.join(os.path.dirname(src_path), f".ctools_tmp_scale_{os.getpid()}{ext_suffix}")
            if os.path.exists(tmp_path):
                os.remove(tmp_path)
            ok_save = Gimp.file_save(Gimp.RunMode.NONINTERACTIVE, img, Gio.File.new_for_path(tmp_path), None)
            img.delete()
            img = None
            if not ok_save or not verify_xcf_file(tmp_path):
                raise RuntimeError("GIMP-Speicherung ergab keine gültige XCF-Datei – Original bleibt unberührt.")
            if keep_backup:
                bak_path = unique_backup_path(src_path)
                move_with_retry(src_path, bak_path, use_replace=False)
                move_with_retry(tmp_path, src_path, use_replace=False)
                tmp_path = None
            else:
                move_with_retry(tmp_path, src_path, use_replace=True)
                tmp_path = None
            emit_log(f"Skaliert (Original ersetzt): {fname} ({orig_w}×{orig_h} → {target_w}×{target_h} px @ {int(round(target_dpi))} dpi, {interp_key})", 'ok')
            return {'output_path': src_path, 'orig_w': orig_w, 'orig_h': orig_h, 'target_w': target_w, 'target_h': target_h, 'output_mode': 'xcf_overwrite'}
    except Exception:
        if tmp_path and os.path.exists(tmp_path):
            try:
                os.remove(tmp_path)
            except Exception:
                pass
        raise
    finally:
        if img is not None:
            try:
                img.delete()
            except Exception:
                pass


def main():
    job_path = os.environ.get('CTOOLS_GIMP_JOB', '')
    if not job_path or not os.path.isfile(job_path):
        emit_log("CTOOLS_GIMP_JOB fehlt oder existiert nicht.", 'error')
        return

    with open(job_path, 'r', encoding='utf-8-sig') as f:
        job = json.load(f)

    mode = job.get('mode', '')
    result_file = job.get('result_file', '')
    try:
        if mode == 'modify_xcf':
            res = run_modify_xcf(job)
        elif mode == 'export_profile':
            res = run_export_profile(job)
        elif mode == 'scale_xcf':
            res = run_scale_xcf(job)
        else:
            raise RuntimeError(f"Unbekannter GIMP-Engine-Modus: {mode}")
        res['success'] = True
    except Exception as ex:
        emit_log(f"Kritischer GIMP-Batch-Fehler: {ex}\n{traceback.format_exc()}", 'error')
        res = {'success': False, 'error': str(ex)}

    if result_file:
        with open(result_file, 'w', encoding='utf-8') as rf:
            json.dump(res, rf, ensure_ascii=False, indent=2)


main()
